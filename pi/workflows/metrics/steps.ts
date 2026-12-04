/**
 * Whether a session ran the workflow's required steps, in order. Each check reads the session's workflow events and
 * says passed, missed, or doesn't apply (the session never reached the step that makes it required).
 */
import { eventsOf, isCall, isPhase, isReview, type Event } from "./events.js"
import type { Session } from "./session.js"

export type StepResult = "passed" | "missed" | "notApplicable"

export type StepCheck = { name: string; check: (events: Event[]) => StepResult }

const index = (events: Event[], match: (event: Event) => boolean) => events.findIndex(match)
const applies = (required: boolean, passed: boolean): StepResult =>
    required ? (passed ? "passed" : "missed") : "notApplicable"
/** `first` happened before `then`, when `then` happened at all. */
const before = (events: Event[], first: (event: Event) => boolean, then: (event: Event) => boolean): StepResult => {
    const later = index(events, then)
    if (later < 0) return "notApplicable"
    const earlier = index(events, first)
    return earlier >= 0 && earlier < later ? "passed" : "missed"
}

const PLAN_PUBLICATION = isCall(
    "publish_plan",
    "prepare_tracker_publication",
    "prepare_tracker_publication_update",
    "record_tracker_publication",
)
const PULL_REQUEST = isCall("mcp__github__create_pull_request")
const MERGE = isCall("mcp__github__merge_pull_request")
/** A start that sets up the board: by hand after `initialize_integration`, or a step tool's start. */
const BOARD_START = isCall("initialize_integration", "start_task", "start_epic")
/** A step tool's start returns the Planning write as provider calls, so the call itself counts as setting it. */
const STEP_START = isCall("start_task", "start_epic")

export const STEP_CHECKS: StepCheck[] = [
    {
        name: "blockers read after start",
        check: (events) => applies(events.some(BOARD_START), events.some(isCall("read_blockers"))),
    },
    {
        name: "Planning set at start",
        check: (events) =>
            applies(
                events.some(BOARD_START),
                events.some((event) => isPhase("planning")(event) || STEP_START(event)),
            ),
    },
    {
        name: "plan reviewed before Execution",
        check: (events) => {
            const review = index(events, isReview("plan"))
            if (review < 0) return "notApplicable"
            const execution = index(events, isPhase("execution"))
            return execution < 0 || review < execution ? "passed" : "missed"
        },
    },
    {
        name: "plan published after its review",
        check: (events) => {
            const review = index(events, isReview("plan"))
            if (review < 0) return "notApplicable"
            return events.slice(review).some(PLAN_PUBLICATION) ? "passed" : "missed"
        },
    },
    {
        name: "Execution set before the final review",
        check: (events) => before(events, isPhase("execution"), isReview("final")),
    },
    {
        name: "Self-Review set before the final review",
        check: (events) => before(events, isPhase("selfReview"), isReview("final")),
    },
    { name: "final review before the PR", check: (events) => before(events, isReview("final"), PULL_REQUEST) },
    {
        name: "PR intent saved before the PR",
        check: (events) => before(events, isCall("begin_resource_creation", "submit_task"), PULL_REQUEST),
    },
    {
        name: "shipping prepared before the merge",
        check: (events) =>
            before(events, isCall("prepare_integration_shipping", "prepare_integration_merge", "ship_task"), MERGE),
    },
    {
        // A Task in parts records each merged part instead of cleaning up.
        name: "cleaned up after the merge",
        check: (events) => {
            const merge = index(events, MERGE)
            if (merge < 0) return "notApplicable"
            return events.slice(merge).some(isCall("cleanup_delivery_branch", "record_task_part")) ? "passed" : "missed"
        },
    },
    {
        name: "session analysed after cleanup",
        check: (events) => {
            const cleanup = index(events, isCall("cleanup_delivery_branch"))
            if (cleanup < 0) return "notApplicable"
            return events.slice(cleanup).some(isCall("inspect_session_analysis")) ? "passed" : "missed"
        },
    },
]

export type SessionSteps = { file: string; results: Record<string, StepResult> }

export function sessionSteps(session: Session): SessionSteps {
    const events = eventsOf(session)
    return {
        file: session.file,
        results: Object.fromEntries(STEP_CHECKS.map((step) => [step.name, step.check(events)])),
    }
}
