/**
 * The ordered workflow events a session's tool calls produced: each successful call, with the Phase or review phase
 * it named. The stage assignment and the step-order checks both read these.
 */
import { toolCalls, type ModelCall, type Session } from "./session.js"

export type Event = {
    /** The index of the turn the call was made in. */
    turn: number
    name: string
    /** For a Phase change (a Phase mutation, or `set_activity`'s `activity`), the target Phase; for a review, its phase. */
    phase?: string
}

const PHASED = /^(prepare_github_phase_mutation|prepare_linear_phase_mutation|set_activity|review_task|review_epic)$/
/** The field naming a phased call's phase: `set_activity` calls it `activity`. */
const PHASE_FIELD = "(?:phase|activity)"

/**
 * Every successful call, in order, with its phase when it names one. The nth call to a phased tool in a script pairs
 * with the nth phase the source names for it, counting failed calls too, so a failure doesn't shift the pairing.
 */
export function eventsOf(session: Session): Event[] {
    return session.turns.flatMap((turn, index) =>
        turn.calls.flatMap((call) => {
            const phases = sourcePhases(call)
            const seen = new Map<string, number>()
            return toolCalls(call).flatMap((inner): Event[] => {
                const nth = seen.get(inner.name) ?? 0
                seen.set(inner.name, nth + 1)
                switch (inner.outcome.kind) {
                    case "failed":
                        return []
                    case "ok":
                        break
                }
                if (!PHASED.test(inner.name)) return [{ turn: index, name: inner.name }]
                const phase = argumentPhase(inner.args) ?? phases.get(inner.name)?.[nth]
                return [{ turn: index, name: inner.name, ...(phase ? { phase } : {}) }]
            })
        }),
    )
}

/** The phase in a call's own arguments, when they weren't cut before it. */
function argumentPhase(args: string): string | undefined {
    return args.match(new RegExp(`"${PHASE_FIELD}"\\s*:\\s*"([A-Za-z]+)"`))?.[1]
}

/**
 * The phase each phased call names in a Codemode script, in source order: the first `phase` field after each
 * `<tool>(`, before the next tool call. A Codemode inner call's arguments are cut at 200 characters, and a Phase
 * mutation names `phase` after its long `native` read, so the source is the only place it survives.
 */
function sourcePhases(call: ModelCall): Map<string, string[]> {
    const phases = new Map<string, string[]>()
    if (call.kind !== "codemode") return phases
    const source = call.source
    const starts = [...source.matchAll(/\b([a-z_]+)\s*\(/g)].filter((match) => PHASED.test(match[1]))
    const anyCall = /tools(\.[A-Za-z_]+|\[[^\]]+\])\s*\(/g
    for (const start of starts) {
        anyCall.lastIndex = start.index + start[0].length
        const next = anyCall.exec(source)
        const span = source.slice(start.index, next ? next.index : undefined)
        const phase = span.match(new RegExp(`["']?${PHASE_FIELD}["']?\\s*:\\s*["']([A-Za-z]+)["']`))?.[1]
        const list = phases.get(start[1]) ?? []
        list.push(phase ?? "")
        phases.set(start[1], list)
    }
    return phases
}

export function isCall(...names: string[]) {
    return (event: Event) => names.includes(event.name)
}

/** A Phase change to `phase`: a Phase mutation, or `set_activity`. A step tool's start sets Planning itself. */
export function isPhase(phase: string) {
    return (event: Event) =>
        (/phase_mutation$/.test(event.name) || event.name === "set_activity") && event.phase === phase
}

export function isReview(phase: string) {
    return (event: Event) => /^review_(task|epic)$/.test(event.name) && event.phase === phase
}
