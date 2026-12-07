import "./host-runtime.ts"

import assert from "node:assert/strict"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { compare, summarize, toBaseline } from "../workflows/metrics/aggregate.ts"
import { sessionFiles } from "../workflows/metrics/cli.ts"
import { eventsOf } from "../workflows/metrics/events.ts"
import { parseSession, readSession, type Session } from "../workflows/metrics/session.ts"
import { guidanceRead, sessionCost, turnStages } from "../workflows/metrics/stages.ts"
import { sessionSteps } from "../workflows/metrics/steps.ts"

/** A call in a fixture turn: a direct tool call, or a Codemode script with the calls it made. */
type FixtureCall =
    | { tool: string; args?: Record<string, unknown>; result?: string; error?: boolean }
    | {
          code: string
          calls: { name: string; args?: string; status?: "ok" | "error" }[]
          result?: string
          error?: boolean
      }

/** pi session entries for a user message and model turns, one second apart. */
function entries(turns: FixtureCall[][], options: { context?: number[] } = {}) {
    const out: Record<string, unknown>[] = [{ type: "session", version: 3, id: "s", timestamp: at(0), cwd: "/repo" }]
    out.push({
        type: "message",
        timestamp: at(0),
        message: { role: "user", content: [{ type: "text", text: "Task: #1" }] },
    })
    turns.forEach((calls, t) => {
        const ids = calls.map((_, c) => `call-${t}-${c}`)
        out.push({
            type: "message",
            timestamp: at(t + 1),
            message: {
                role: "assistant",
                usage: { input: 2, cacheRead: options.context?.[t] ?? 1000, cacheWrite: 0 },
                content: calls.map((call, c) =>
                    "tool" in call
                        ? { type: "toolCall", id: ids[c], name: call.tool, arguments: call.args ?? {} }
                        : { type: "toolCall", id: ids[c], name: "codemode", arguments: { code: call.code } },
                ),
            },
        })
        calls.forEach((call, c) =>
            out.push({
                type: "message",
                timestamp: at(t + 1),
                message: {
                    role: "toolResult",
                    toolCallId: ids[c],
                    toolName: "tool" in call ? call.tool : "codemode",
                    isError: call.error ?? false,
                    content: [{ type: "text", text: call.result ?? "ok" }],
                    ...("tool" in call
                        ? {}
                        : {
                              details: {
                                  calls: call.calls.map((i) => ({
                                      name: i.name,
                                      args: i.args ?? "{}",
                                      status: i.status ?? "ok",
                                  })),
                              },
                          }),
                },
            }),
        )
    })
    return out
}

function at(seconds: number): string {
    return new Date(Date.UTC(2026, 11, 1, 0, 0, seconds)).toISOString()
}

function session(turns: FixtureCall[][], options: { context?: number[] } = {}): Session {
    return parseSession("/sessions/s.jsonl", entries(turns, options) as never)
}

/** A Codemode call to one tool, with the arguments Codemode records cut at 200 characters, as pi does. */
function script(name: string, code: string, args: Record<string, unknown> = {}): FixtureCall {
    const text = JSON.stringify(args)
    return { code, calls: [{ name, args: text.length > 200 ? text.slice(0, 197) + "..." : text }] }
}

const LONG_NATIVE = {
    item: {
        tool: "mcp__github__projects_get",
        arguments: {
            method: "get_project_item",
            owner: "o",
            project_number: 2,
            item_id: 1,
            field_names: ["Status", "Phase"],
        },
        response: "x".repeat(300),
    },
}
const phase = (target: string) =>
    script(
        "prepare_github_phase_mutation",
        `const p = await tools.prepare_github_phase_mutation({entityDir: dir, native: {item: load("item")}, phase: "${target}"}); return p`,
        { entityDir: ".piton/.local/tasks/1-x", native: LONG_NATIVE, phase: target },
    )
const review = (target: string) => ({ tool: "review_task", args: { entityDir: "d", phase: target } })
const call = (tool: string, result = "{}") => ({ tool, result })

/** A whole Task: start, board setup, blockers, plan, review, publication, implementation, final review, PR, ship. */
const WHOLE_TASK: FixtureCall[][] = [
    [{ tool: "read", args: { path: "/repo/pi/workflows/skills/task/SKILL.md" }, result: "s".repeat(2048) }],
    [{ code: "await describeTool('route_task'); await describeTool('init_task')", calls: [] }],
    [call("route_task")],
    [call("init_task")],
    [call("initialize_integration", "c".repeat(3072))],
    [phase("planning")],
    [call("read_blockers")],
    [{ tool: "read", args: { path: "/repo/src/a.ts" } }],
    [review("plan")],
    [call("prepare_tracker_publication"), call("record_tracker_publication")],
    [phase("execution")],
    [{ tool: "edit", args: { path: "src/a.ts" } }],
    [phase("selfReview")],
    [review("final")],
    [call("begin_resource_creation")],
    [call("mcp__github__create_pull_request")],
    [call("prepare_integration_shipping"), call("prepare_integration_merge")],
    [call("mcp__github__merge_pull_request")],
    [call("cleanup_delivery_branch")],
    [call("inspect_session_analysis")],
]

const without = (name: string) => WHOLE_TASK.filter((turn) => !turn.some((c) => "tool" in c && c.tool === name))

const activity = (target: string) =>
    script("set_activity", `await tools.set_activity({entityDir: dir, activity: "${target}"})`, {
        entityDir: ".piton/.local/tasks/1-x",
        activity: target,
    })
/** The same lifecycle through the step tools: the start, Phase, publication, submission, and shipping as steps. */
const STEP_TASK: FixtureCall[][] = [
    [{ tool: "read", args: { path: "/repo/pi/workflows/skills/epic/SKILL.md" }, result: "s".repeat(2048) }],
    [call("start_epic")],
    [call("start_epic")],
    [
        {
            code: "run next",
            calls: [
                { name: "mcp__github__projects_write", args: "{}" },
                { name: "read_blockers", args: "{}" },
            ],
        },
    ],
    [{ tool: "read", args: { path: "/repo/src/a.ts" } }],
    [review("plan")],
    [call("publish_plan")],
    [activity("execution")],
    [{ tool: "edit", args: { path: "src/a.ts" } }],
    [activity("selfReview")],
    [review("final")],
    [call("submit_task")],
    [call("mcp__github__create_pull_request")],
    [call("ship_task")],
    [call("mcp__github__merge_pull_request")],
    [call("cleanup_delivery_branch")],
    [call("inspect_session_analysis")],
]

describe("workflow metrics", () => {
    it("reads Codemode scripts with their inner calls and source, and failed calls with their error", () => {
        const s = session([
            [phase("planning")],
            [{ tool: "route_task", error: true, result: "Error: invalid entity metadata" }],
        ])
        assert.equal(s.turns.length, 2)
        const first = s.turns[0].calls[0]
        assert.equal(first.kind, "codemode")
        assert.match(first.kind === "codemode" ? first.source : "", /phase: "planning"/)
        const second = s.turns[1].calls[0]
        const outcome = second.kind === "direct" ? second.call.outcome : undefined
        assert.equal(outcome?.kind, "failed")
        assert.match(outcome?.kind === "failed" ? outcome.error : "", /invalid entity metadata/)
    })

    it("finds a Phase cut from Codemode's recorded arguments in the script source", () => {
        const s = session([[phase("planning")], [phase("selfReview")]])
        const recorded = s.turns[0].calls[0]
        assert.ok(recorded.kind === "codemode" && !recorded.inner[0].args.includes('"phase"'))
        assert.deepEqual(
            eventsOf(s).map((event) => event.phase),
            ["planning", "selfReview"],
        )
    })

    it("pairs each phased call in one script with its own phase", () => {
        const code = `await tools.review_task({entityDir: d, phase: "final"}); await tools.prepare_github_phase_mutation({entityDir: d, native: n, phase: "none"})`
        const s = session([[{ code, calls: [{ name: "review_task" }, { name: "prepare_github_phase_mutation" }] }]])
        assert.deepEqual(
            eventsOf(s).map((event) => `${event.name}:${event.phase}`),
            ["review_task:final", "prepare_github_phase_mutation:none"],
        )
    })

    it("leaves failed inner calls out of the events, without shifting the next call's phase", () => {
        const code = `await tools.review_task({entityDir: d, phase: "final"}).catch(() => {}); await tools.review_task({entityDir: d, phase: "interim"})`
        const s = session([[{ code, calls: [{ name: "review_task", status: "error" }, { name: "review_task" }] }]])
        assert.deepEqual(
            eventsOf(s).map((event) => event.phase),
            ["interim"],
        )
    })

    it("assigns each turn its lifecycle stage, with board setup in the start", () => {
        assert.deepEqual(turnStages(session(WHOLE_TASK)), [
            ...["pre", "pre"],
            ...["start", "start", "start", "start", "start"],
            ...["plan", "plan", "plan"],
            ...["implement", "implement"],
            ...["review", "review"],
            ...["submit", "submit"],
            ...["ship", "ship", "ship", "ship"],
        ])
    })

    it("reads a lifecycle run through the step tools as it reads the older tools", () => {
        const s = session(STEP_TASK)
        assert.deepEqual(turnStages(s), [
            "pre",
            ...["start", "start", "start"],
            ...["plan", "plan", "plan"],
            ...["implement", "implement"],
            ...["review", "review"],
            ...["submit", "submit"],
            ...["ship", "ship", "ship", "ship"],
        ])
        assert.equal(sessionCost(s).start?.turns, 4)
        assert.deepEqual(new Set(Object.values(sessionSteps(s).results)), new Set(["passed"]))
    })

    it("ends a start without a blocker check at its Planning write", () => {
        const s = session([
            [call("route_task")],
            [call("initialize_integration")],
            [phase("planning")],
            [{ tool: "read", args: { path: "x" } }],
        ])
        assert.deepEqual(turnStages(s), ["start", "start", "start", "plan"])
    })

    it("counts guidance read through bash, with shell variables expanded, but not searches", () => {
        const bash = (command: string) => guidanceRead("bash", JSON.stringify({ command }))
        assert.deepEqual(bash("cat /repo/pi/workflows/references/core.md"), ["workflows/references/core.md"])
        // The form agents use: a variable for the folder, then several files.
        assert.deepEqual(bash("D=/repo/pi/workflows/references; cat $D/core.md $D/deliverable.md; ls .piton"), [
            "workflows/references/core.md",
            "workflows/references/deliverable.md",
        ])
        assert.deepEqual(bash('P="/repo/pi/workflows/references/deliverable"; sed -n 1,40p ${P}/shipping.md'), [
            "workflows/references/deliverable/shipping.md",
        ])
        // A search prints matching lines only, not the file.
        assert.deepEqual(bash("rg -n gate /repo/pi/workflows/references/planning.md"), [])
        // A Codemode call's arguments may be cut short, so they aren't JSON.
        assert.deepEqual(guidanceRead("bash", '{"command":"cat /repo/pi/workflows/skills/task/SKILL.md; ls'), [
            "workflows/skills/task/SKILL.md",
        ])
        assert.deepEqual(guidanceRead("read", JSON.stringify({ path: "/repo/pi/workflows/references/core.md" })), [
            "workflows/references/core.md",
        ])
        assert.deepEqual(guidanceRead("edit", JSON.stringify({ path: "/repo/pi/workflows/references/core.md" })), [])
    })

    it("measures guidance, lookups, replies, failures, and the start", () => {
        const cost = sessionCost(session(WHOLE_TASK, { context: WHOLE_TASK.map((_, t) => 10_000 + t * 1000) }))
        assert.equal(cost.turns, WHOLE_TASK.length)
        assert.equal(cost.stages.pre?.guidanceBytes, 2048)
        assert.deepEqual(cost.stages.pre?.guidance, ["workflows/skills/task/SKILL.md"])
        assert.equal(cost.stages.pre?.lookups, 2)
        assert.deepEqual(cost.stages.start?.replies.initialize_integration, [3072])
        assert.equal(cost.stages.plan?.replies.read, undefined)
        assert.deepEqual(cost.start, { turns: 7, seconds: 7, context: 16_002 })
        const failed = sessionCost(
            session([[{ tool: "inspect_gate", error: true, result: "Validation failed: current: missing" }]]),
        )
        assert.deepEqual(failed.stages.pre?.failures, [
            { name: "inspect_gate", error: "Validation failed: current: missing" },
        ])
    })

    it("passes every step check for a whole Task", () => {
        assert.deepEqual(new Set(Object.values(sessionSteps(session(WHOLE_TASK)).results)), new Set(["passed"]))
    })

    it("reports a missed step, and doesn't apply checks a session never reached", () => {
        assert.equal(sessionSteps(session(without("read_blockers"))).results["blockers read after start"], "missed")
        const planOnly = sessionSteps(session(WHOLE_TASK.slice(0, 10))).results
        assert.equal(planOnly["plan reviewed before Execution"], "passed")
        assert.equal(planOnly["final review before the PR"], "notApplicable")
        assert.equal(planOnly["cleaned up after the merge"], "notApplicable")
    })

    it("counts a merged part's record as its cleanup", () => {
        const parts = WHOLE_TASK.map((turn) =>
            turn.some((c) => "tool" in c && c.tool === "cleanup_delivery_branch") ? [call("record_task_part")] : turn,
        )
        const results = sessionSteps(session(parts)).results
        assert.equal(results["cleaned up after the merge"], "passed")
        assert.equal(results["session analysed after cleanup"], "notApplicable")
    })

    it("summarizes sessions and compares against a baseline", () => {
        const sessions = [session(WHOLE_TASK), session(WHOLE_TASK.slice(0, 10))]
        const summary = summarize(sessions.map(sessionCost), sessions.map(sessionSteps))
        assert.equal(summary.sessions, 2)
        assert.equal(summary.start.turns, 7)
        assert.equal(summary.lifecycle.sessions, 1)
        assert.equal(summary.guidance["workflows/skills/task/SKILL.md"], 2)
        assert.equal(summary.replies.initialize_integration.medianKB, 3)
        assert.equal(summary.steps["blockers read after start"].passed, 2)
        const lighter = WHOLE_TASK.slice(2)
        const after = summarize([sessionCost(session(lighter))], [sessionSteps(session(lighter))])
        const changes = compare(toBaseline(summary, "two fixtures"), toBaseline(after, ""))
        assert.equal(
            changes.find((change) => change.measure === "pre lookups"),
            undefined,
        )
        const start = changes.find((change) => change.measure === "start turns")
        assert.deepEqual(start && [start.before, start.after, start.change], [7, 5, "-29%"])
    })

    it("reads session files, folders, and lists", () => {
        const dir = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-metrics-"))
        try {
            const a = path.join(dir, "a.jsonl")
            const b = path.join(dir, "b.jsonl")
            for (const file of [a, b])
                fs.writeFileSync(
                    file,
                    entries(WHOLE_TASK)
                        .map((e) => JSON.stringify(e))
                        .join("\n") + "\n",
                )
            const list = path.join(dir, "list.txt")
            fs.writeFileSync(list, `# sessions\n${b}\n\n${a}\n`)
            assert.deepEqual(sessionFiles([dir]), [a, b])
            assert.deepEqual(sessionFiles([`@${list}`, a]), [b, a])
            assert.equal(readSession(a).turns.length, WHOLE_TASK.length)
        } finally {
            fs.rmSync(dir, { recursive: true, force: true })
        }
    })
})
