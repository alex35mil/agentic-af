/**
 * Where a session's turns and context went, by workflow lifecycle stage. A turn belongs to the stage set by the last
 * workflow call before it, or in it; turns before the first such call are `pre`.
 */
import { eventsOf, type Event } from "./events.js"
import { toolCalls, type Session } from "./session.js"

export const STAGES = ["pre", "start", "resume", "plan", "implement", "review", "submit", "ship"] as const
export type Stage = (typeof STAGES)[number]

export type StageCost = {
    turns: number
    seconds: number
    /** The largest context any turn in the stage saw, in tokens. */
    maxContext: number
    outputBytes: number
    /** Bytes of workflow skills and references read, and which files. */
    guidanceBytes: number
    guidance: string[]
    /** `describeTool`, `searchTools`, and `describeNamespace` calls in Codemode scripts. */
    lookups: number
    /** Reply bytes of each workflow tool called alone in its call, so its size is its own. */
    replies: Record<string, number[]>
    failures: { name: string; error: string }[]
}

export type SessionCost = {
    file: string
    turns: number
    userMessages: number
    minutes: number
    /** The first turn's context: pi's base prompt, tools, and the first message. */
    baseContext: number
    finalContext: number
    stages: Partial<Record<Stage, StageCost>>
    /** From the first user message to the end of the start stage; absent when the session never started work. */
    start?: { turns: number; seconds: number; context: number }
}

/** Which stage a workflow event starts, if any. */
export function stageOf(event: Event): Stage | undefined {
    switch (event.name) {
        case "route_task":
        case "route_epic":
        case "inspect_adoption":
        case "preflight_task":
        case "preflight_epic":
        case "init_task":
        case "init_local_task":
        case "init_github_epic":
        case "init_linear_epic":
        case "initialize_integration":
        case "start_task":
        case "start_epic":
            return "start"
        case "resume_integration":
            return "resume"
        case "review_task":
        case "review_epic":
            switch (event.phase) {
                case "plan":
                    return "plan"
                case "final":
                case "interim":
                    return "review"
                default:
                    return undefined
            }
        case "prepare_github_phase_mutation":
        case "prepare_linear_phase_mutation":
        case "set_activity":
            switch (event.phase) {
                case "planning":
                    return "plan"
                case "execution":
                    return "implement"
                case "selfReview":
                    return "review"
                default:
                    return undefined
            }
        case "begin_resource_creation":
        case "submit_task":
            return "submit"
        case "prepare_integration_shipping":
        case "ship_task":
            return "ship"
        default:
            return undefined
    }
}

/**
 * The stage each turn ran in. The start runs to the end of board setup, which sets Planning: the start's last turn is
 * the one that sets it, or the start's blocker check when that comes after it. Planning work begins on the next turn.
 */
export function turnStages(session: Session): Stage[] {
    const events = eventsOf(session)
    const setupEnd = boardSetupEnd(events)
    const byTurn = new Map<number, Event[]>()
    for (const event of events) byTurn.set(event.turn, [...(byTurn.get(event.turn) ?? []), event])
    let stage: Stage = "pre"
    return session.turns.map((_, index) => {
        if (setupEnd !== undefined && index === setupEnd + 1 && stage === "start") stage = "plan"
        for (const event of byTurn.get(index) ?? []) {
            const started = stageOf(event)
            const setup = setupEnd !== undefined && index <= setupEnd && started === "plan"
            if (started && !setup) stage = started
        }
        return stage
    })
}

/**
 * The turn board setup ends in, when the session started work and set Planning during the start. A step tool's start
 * (`start_task`, `start_epic`) returns the Planning write as provider calls, so its start ends with the blocker check
 * it returns, or on its own turn when there is none.
 */
function boardSetupEnd(events: Event[]): number | undefined {
    const start = events.findIndex((event) => stageOf(event) === "start")
    if (start < 0) return undefined
    // The last call to the step's start is the one that initialized and returned the board writes.
    let stepStart = -1
    for (let i = events.length - 1; i >= start && stepStart < 0; i--)
        if (events[i].name === "start_task" || events[i].name === "start_epic") stepStart = i
    const planning =
        stepStart >= 0
            ? stepStart
            : events.findIndex((event, i) => i > start && isPhaseChange(event) && event.phase === "planning")
    if (planning < 0) return undefined
    // Another stage's work (a plan review, Execution) ends the start even without a blocker check.
    const after = events.slice(planning + 1)
    const otherStage = after.findIndex((event) => {
        const stage = stageOf(event)
        return stage !== undefined && stage !== "start" && !(isPhaseChange(event) && stage === "plan")
    })
    const window = otherStage < 0 ? after : after.slice(0, otherStage)
    const blockers = window.find((event) => event.name === "read_blockers")
    return Math.max(events[planning].turn, blockers?.turn ?? -1)
}

/** A Phase change: a Phase mutation, or the `set_activity` step that writes one. */
function isPhaseChange(event: Event): boolean {
    return /phase_mutation$/.test(event.name) || event.name === "set_activity"
}

const GUIDANCE = /workflows\/(skills|references)\/(.+\.md)/
const LOOKUP = /\b(describeTool|searchTools|describeNamespace)\s*\(/g
const GENERAL_TOOLS = new Set(["read", "bash", "edit", "write", "codemode", "review", "fetch", "web_search"])

/** Whether a call is a workflow tool's: not one of pi's general tools or a provider's MCP tool. */
export function isWorkflowTool(name: string): boolean {
    return !GENERAL_TOOLS.has(name) && !name.startsWith("mcp__")
}

export function sessionCost(session: Session): SessionCost {
    const stages = turnStages(session)
    const costs: Partial<Record<Stage, StageCost>> = {}
    const spans: Partial<Record<Stage, { first: number; last: number }>> = {}
    session.turns.forEach((turn, index) => {
        const stage = stages[index]
        const cost = (costs[stage] ??= emptyCost())
        const span = (spans[stage] ??= { first: turn.at, last: turn.at })
        span.last = turn.at
        cost.turns++
        cost.maxContext = Math.max(cost.maxContext, turn.context)
        for (const call of turn.calls) {
            const bytes = call.kind === "direct" ? call.call.resultBytes : call.resultBytes
            cost.outputBytes += bytes
            const inner = toolCalls(call)
            const reads = inner.flatMap((c) => (c.name === "read" ? [c.args.match(GUIDANCE)?.[0]] : [])).filter(Boolean)
            if (reads.length > 0) {
                cost.guidanceBytes += bytes
                for (const read of reads) if (!cost.guidance.includes(read!)) cost.guidance.push(read!)
            }
            if (call.kind === "codemode") cost.lookups += [...call.source.matchAll(LOOKUP)].length
            if (inner.length === 1 && isWorkflowTool(inner[0].name))
                (cost.replies[inner[0].name] ??= []).push(inner[0].resultBytes)
            for (const c of inner)
                switch (c.outcome.kind) {
                    case "failed":
                        cost.failures.push({ name: c.name, error: c.outcome.error })
                        break
                    case "ok":
                        break
                }
        }
    })
    for (const stage of STAGES) {
        const span = spans[stage]
        if (span && costs[stage]) costs[stage]!.seconds = Math.round((span.last - span.first) / 1000)
    }
    const last = session.turns.at(-1)
    const startEnd =
        stages.indexOf("start") < 0 ? -1 : stages.findIndex((stage) => stage !== "pre" && stage !== "start")
    const begin = session.startedAt ?? session.turns[0]?.at ?? 0
    return {
        file: session.file,
        turns: session.turns.length,
        userMessages: session.userMessages,
        minutes: last ? round((last.at - begin) / 60000, 1) : 0,
        baseContext: session.turns[0]?.context ?? 0,
        finalContext: last?.context ?? 0,
        stages: costs,
        ...(startEnd > 0
            ? {
                  start: {
                      turns: startEnd,
                      seconds: Math.round((session.turns[startEnd - 1].at - begin) / 1000),
                      context: session.turns[startEnd - 1].context,
                  },
              }
            : {}),
    }
}

function emptyCost(): StageCost {
    return {
        turns: 0,
        seconds: 0,
        maxContext: 0,
        outputBytes: 0,
        guidanceBytes: 0,
        guidance: [],
        lookups: 0,
        replies: {},
        failures: [],
    }
}

function round(value: number, digits: number): number {
    const scale = 10 ** digits
    return Math.round(value * scale) / scale
}
