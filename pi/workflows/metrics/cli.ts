/**
 * `mise run workflows:measure`: what workflows cost and whether they ran their steps, from pi session files.
 *
 *   workflows:measure <session.jsonl | folder | @list>... [--json] [--compare <baseline.json>] [--save <baseline.json>]
 *
 * A folder means every `.jsonl` file in it; `@list` means a file naming one session file per line. Text output lists
 * each session's stages and missed steps, then the summary; `--json` prints the per-session costs, step results, and
 * the summary. `--compare` adds the change against a saved baseline; `--save` writes these sessions' baseline.
 */
import * as fs from "node:fs"
import * as path from "node:path"
import { pathToFileURL } from "node:url"

import { compare, summarize, toBaseline, type Baseline, type Summary } from "./aggregate.js"
import { readSession } from "./session.js"
import { sessionCost, STAGES, type SessionCost } from "./stages.js"
import { sessionSteps, type SessionSteps } from "./steps.js"

type Options = { inputs: string[]; json: boolean; compare?: string; save?: string; note?: string }

function parseOptions(argv: string[]): Options {
    const options: Options = { inputs: [], json: false }
    for (let i = 0; i < argv.length; i++) {
        const arg = argv[i]
        switch (arg) {
            case "--json":
                options.json = true
                break
            case "--compare":
            case "--save":
            case "--note": {
                const value = argv[++i]
                if (!value) throw new Error(`${arg} needs a value`)
                options[arg.slice(2) as "compare" | "save" | "note"] = value
                break
            }
            default:
                if (arg.startsWith("--")) throw new Error(`unknown option ${arg}`)
                options.inputs.push(arg)
        }
    }
    if (options.inputs.length === 0) throw new Error(USAGE)
    return options
}

const USAGE =
    "usage: mise run workflows:measure -- <session.jsonl | folder | @list>... [--json] [--compare <baseline.json>] [--save <baseline.json> --note <text>]"

/** The session files the inputs name, in order, without duplicates. */
export function sessionFiles(inputs: string[], cwd = process.cwd()): string[] {
    const files = inputs.flatMap((input) => {
        if (input.startsWith("@"))
            return fs
                .readFileSync(path.resolve(cwd, input.slice(1)), "utf8")
                .split("\n")
                .map((line) => line.trim())
                .filter((line) => line !== "" && !line.startsWith("#"))
        const resolved = path.resolve(cwd, input)
        if (fs.statSync(resolved).isDirectory())
            return fs
                .readdirSync(resolved)
                .filter((name) => name.endsWith(".jsonl"))
                .sort()
                .map((name) => path.join(resolved, name))
        return [resolved]
    })
    return [...new Set(files)]
}

function textReport(
    costs: SessionCost[],
    steps: SessionSteps[],
    summary: Summary,
    changes?: ReturnType<typeof compare>,
) {
    const lines: string[] = []
    costs.forEach((cost, i) => {
        const start = cost.start
            ? `, start ${cost.start.turns} turns ${cost.start.seconds}s ${k(cost.start.context)}`
            : ""
        lines.push(`${path.basename(path.dirname(cost.file))}/${path.basename(cost.file)}`)
        lines.push(
            `  ${cost.turns} turns, ${cost.minutes} min, base ${k(cost.baseContext)}, final ${k(cost.finalContext)}${start}`,
        )
        for (const stage of STAGES) {
            const s = cost.stages[stage]
            if (!s) continue
            lines.push(
                `  ${stage.padEnd(9)} turns=${s.turns} s=${s.seconds} maxCtx=${k(s.maxContext)} out=${kb(s.outputBytes)} guidance=${kb(s.guidanceBytes)} lookups=${s.lookups} failed=${s.failures.length}`,
            )
        }
        const missed = Object.entries(steps[i].results).filter(([, r]) => r === "missed")
        for (const [name] of missed) lines.push(`  missed: ${name}`)
    })
    lines.push("", `# ${summary.sessions} sessions`)
    const st = summary.start
    lines.push(
        `start (${st.sessions}): ${st.turns} turns, ${st.seconds}s, ${k(st.context)} context, ${st.guidanceKB} KB guidance, ${st.lookups} lookups`,
    )
    const lc = summary.lifecycle
    lines.push(
        `whole lifecycle (${lc.sessions}): ${lc.turns} turns, ${lc.guidanceKB} KB guidance, ${lc.lookups} lookups`,
    )
    for (const [stage, s] of Object.entries(summary.stages))
        lines.push(
            `  ${stage.padEnd(9)} (${s.sessions}) turns=${s.turns} s=${s.seconds} guidance=${s.guidanceKB}KB lookups=${s.lookups} out=${s.outputKB}KB`,
        )
    lines.push("", "guidance files (sessions reading them):")
    for (const [file, count] of Object.entries(summary.guidance)) lines.push(`  ${count}  ${file}`)
    lines.push("", "workflow tool replies (count, median KB, max KB):")
    for (const [tool, r] of Object.entries(summary.replies))
        lines.push(`  ${tool}: ${r.count}, ${r.medianKB}, ${r.maxKB}`)
    lines.push("", "failed calls:")
    for (const [tool, count] of Object.entries(summary.failures)) lines.push(`  ${tool}: ${count}`)
    lines.push("", "steps (passed, missed, n/a):")
    for (const [name, s] of Object.entries(summary.steps)) {
        lines.push(`  ${name}: ${s.passed}, ${s.missed.length}, ${s.notApplicable}`)
        for (const file of s.missed) lines.push(`      missed in ${path.basename(path.dirname(file))}`)
    }
    if (changes) {
        lines.push("", "change against the baseline:")
        for (const c of changes) lines.push(`  ${c.measure}: ${c.before} → ${c.after} (${c.change})`)
    }
    return lines.join("\n")
}

const k = (tokens: number) => `${Math.round(tokens / 1000)}k`
const kb = (bytes: number) => `${Math.round((bytes / 1024) * 10) / 10}KB`

export function main(argv: string[]): number {
    let options: Options
    try {
        options = parseOptions(argv)
    } catch (error) {
        console.error(error instanceof Error ? error.message : String(error))
        return 2
    }
    const sessions = sessionFiles(options.inputs).map(readSession)
    const costs = sessions.map(sessionCost)
    const steps = sessions.map(sessionSteps)
    const summary = summarize(costs, steps)
    const baseline = toBaseline(summary, options.note ?? "")
    const changes = options.compare
        ? compare(JSON.parse(fs.readFileSync(options.compare, "utf8")) as Baseline, baseline)
        : undefined
    if (options.save) fs.writeFileSync(options.save, JSON.stringify(baseline, null, 4) + "\n")
    if (options.json) console.log(JSON.stringify({ costs, steps, summary, ...(changes ? { changes } : {}) }, null, 2))
    else console.log(textReport(costs, steps, summary, changes))
    return 0
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href)
    process.exit(main(process.argv.slice(2)))
