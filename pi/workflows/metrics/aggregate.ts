/**
 * Workflow cost across sessions: medians per stage and for the start, guidance files and how many sessions read them,
 * reply sizes per workflow tool, schema lookups, failures per tool, and step-order totals. A baseline is the numbers
 * only; comparing two shows the change.
 */
import { STAGES, type SessionCost, type Stage } from "./stages.js"
import { STEP_CHECKS, type SessionSteps } from "./steps.js"

export type StageSummary = {
    sessions: number
    turns: number
    seconds: number
    guidanceKB: number
    lookups: number
    outputKB: number
}

export type Summary = {
    sessions: number
    start: { sessions: number; turns: number; seconds: number; context: number; guidanceKB: number; lookups: number }
    stages: Partial<Record<Stage, StageSummary>>
    lifecycle: { sessions: number; turns: number; guidanceKB: number; lookups: number }
    guidance: Record<string, number>
    replies: Record<string, { count: number; medianKB: number; maxKB: number }>
    failures: Record<string, number>
    steps: Record<string, { passed: number; missed: string[]; notApplicable: number }>
}

/** A start longer than this many turns is a conversation, not a start, and stays out of the start medians. */
const LONG_START = 100

export function summarize(costs: SessionCost[], steps: SessionSteps[]): Summary {
    const started = costs.filter((cost) => cost.start && cost.start.turns < LONG_START)
    const startStages = (cost: SessionCost) => [cost.stages.pre, cost.stages.start]
    const stages: Partial<Record<Stage, StageSummary>> = {}
    for (const stage of STAGES) {
        const with_ = costs.flatMap((cost) => (cost.stages[stage] ? [cost.stages[stage]!] : []))
        if (with_.length === 0) continue
        stages[stage] = {
            sessions: with_.length,
            turns: median(with_.map((s) => s.turns)),
            seconds: median(with_.map((s) => s.seconds)),
            guidanceKB: kb(median(with_.map((s) => s.guidanceBytes))),
            lookups: median(with_.map((s) => s.lookups)),
            outputKB: kb(median(with_.map((s) => s.outputBytes))),
        }
    }
    const shipped = costs.filter((cost) => cost.stages.ship)
    const all = (cost: SessionCost) => Object.values(cost.stages)
    const guidance: Record<string, number> = {}
    const replies: Record<string, number[]> = {}
    const failures: Record<string, number> = {}
    for (const cost of costs) {
        const files = new Set(all(cost).flatMap((stage) => stage.guidance))
        for (const file of files) guidance[file] = (guidance[file] ?? 0) + 1
        for (const stage of all(cost)) {
            for (const [tool, sizes] of Object.entries(stage.replies)) (replies[tool] ??= []).push(...sizes)
            for (const failure of stage.failures) failures[failure.name] = (failures[failure.name] ?? 0) + 1
        }
    }
    return {
        sessions: costs.length,
        start: {
            sessions: started.length,
            turns: median(started.map((cost) => cost.start!.turns)),
            seconds: median(started.map((cost) => cost.start!.seconds)),
            context: median(started.map((cost) => cost.start!.context)),
            guidanceKB: kb(median(started.map((cost) => sum(startStages(cost).map((s) => s?.guidanceBytes ?? 0))))),
            lookups: median(started.map((cost) => sum(startStages(cost).map((s) => s?.lookups ?? 0)))),
        },
        stages,
        lifecycle: {
            sessions: shipped.length,
            turns: median(shipped.map((cost) => cost.turns)),
            guidanceKB: kb(median(shipped.map((cost) => sum(all(cost).map((s) => s.guidanceBytes))))),
            lookups: median(shipped.map((cost) => sum(all(cost).map((s) => s.lookups)))),
        },
        guidance: sortedBy(guidance, (count) => -count),
        replies: Object.fromEntries(
            Object.entries(replies)
                .map(
                    ([tool, sizes]) =>
                        [
                            tool,
                            { count: sizes.length, medianKB: kb(median(sizes)), maxKB: kb(Math.max(...sizes)) },
                        ] as const,
                )
                .sort((a, b) => b[1].medianKB - a[1].medianKB),
        ),
        failures: sortedBy(failures, (count) => -count),
        steps: Object.fromEntries(
            STEP_CHECKS.map(({ name }) => [
                name,
                {
                    passed: steps.filter((s) => s.results[name] === "passed").length,
                    missed: steps.filter((s) => s.results[name] === "missed").map((s) => s.file),
                    notApplicable: steps.filter((s) => s.results[name] === "notApplicable").length,
                },
            ]),
        ),
    }
}

/** The numbers a later change compares against: the summary without session paths. */
export type Baseline = {
    /** Where the measured sessions are listed, and anything a reader must know about them. */
    note: string
    start: Summary["start"]
    stages: Summary["stages"]
    lifecycle: Summary["lifecycle"]
    replies: Record<string, { medianKB: number; maxKB: number }>
    steps: Record<string, { passed: number; missed: number }>
}

export function toBaseline(summary: Summary, note: string): Baseline {
    return {
        note,
        start: summary.start,
        stages: summary.stages,
        lifecycle: summary.lifecycle,
        replies: Object.fromEntries(
            Object.entries(summary.replies).map(([tool, r]) => [tool, { medianKB: r.medianKB, maxKB: r.maxKB }]),
        ),
        steps: Object.fromEntries(
            Object.entries(summary.steps).map(([name, s]) => [name, { passed: s.passed, missed: s.missed.length }]),
        ),
    }
}

export type Change = { measure: string; before: number; after: number; change: string }

/** Every number both have, before and after, with its change in percent. */
export function compare(before: Baseline, after: Baseline): Change[] {
    const changes: Change[] = []
    const add = (measure: string, a: number | undefined, b: number | undefined) => {
        if (a === undefined || b === undefined) return
        const change = a === 0 ? (b === 0 ? "0%" : "new") : `${b >= a ? "+" : ""}${Math.round(((b - a) / a) * 100)}%`
        changes.push({ measure, before: a, after: b, change })
    }
    for (const key of ["turns", "seconds", "context", "guidanceKB", "lookups"] as const)
        add(`start ${key}`, before.start[key], after.start[key])
    for (const key of ["turns", "guidanceKB", "lookups"] as const)
        add(`lifecycle ${key}`, before.lifecycle[key], after.lifecycle[key])
    for (const stage of STAGES)
        for (const key of ["turns", "guidanceKB", "lookups", "outputKB"] as const)
            add(`${stage} ${key}`, before.stages[stage]?.[key], after.stages[stage]?.[key])
    for (const tool of Object.keys(before.replies))
        add(`${tool} reply medianKB`, before.replies[tool]?.medianKB, after.replies[tool]?.medianKB)
    for (const step of Object.keys(before.steps))
        add(`${step} missed`, before.steps[step]?.missed, after.steps[step]?.missed)
    return changes
}

export function median(values: number[]): number {
    if (values.length === 0) return 0
    const sorted = [...values].sort((a, b) => a - b)
    return sorted[Math.floor(sorted.length / 2)]
}

function sum(values: number[]): number {
    return values.reduce((a, b) => a + b, 0)
}

function kb(bytes: number): number {
    return Math.round((bytes / 1024) * 10) / 10
}

function sortedBy(record: Record<string, number>, key: (value: number) => number): Record<string, number> {
    return Object.fromEntries(Object.entries(record).sort((a, b) => key(a[1]) - key(b[1])))
}
