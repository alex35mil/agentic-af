import type { ProviderMutation } from "../integrations/tracker-fields.js"

// The reply every workflow step tool returns (`start_task`, `publish_plan`, `set_activity`, `submit_task`,
// `ship_task`): reads to run first, a stop for the user, or the calls to run in order. A step decides in code and
// calls no provider; the agent runs what it returns in one script.

/**
 * A call in a step's `next`. `record` names the workflow tool that records it: run the call, then `record.tool` with
 * `record.arguments` plus `evidence: { tool, arguments, response }` of the call; when that returns a `mutation`, run it
 * and record it the same way. `retry` names an error the call may fail with transiently: retry it, up to the given
 * attempts, a few seconds apart.
 */
export interface Step extends ProviderMutation {
    record?: ProviderMutation
    retry?: { when: string; attempts: number }
}

/**
 * A read to run first, and the key its evidence goes under. With `list`, the key takes a list: every read under it goes
 * in one array, even when only one read is asked for (a key that collects every page of something).
 */
export interface Read<As extends string = string> extends ProviderMutation {
    as: As
    list?: true
}

/** What a step returns when it needs more before it can decide. */
export interface ReadRequired<As extends string = string> {
    state: "readRequired"
    reads: Read<As>[]
    /** Inputs the agent supplies itself, such as a commit title. */
    also?: string[]
}

/** The user must decide, or something blocks. */
export interface Stop {
    state: "stop"
    reason: string
}

/** The calls to run, in order, and what to do after them. */
export interface Ready<F = undefined> {
    state: "ready"
    next: Step[]
    then?: string
    facts?: F
    /** The state these calls set couldn't be reported to piton's daemon; the next live read corrects it. */
    keptState?: { state: "notReported"; reason: string }
}
