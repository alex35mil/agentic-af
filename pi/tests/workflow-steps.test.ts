import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import {
    type EntityStatus,
    moveEntity,
    readEntity,
    readEntityStatus,
    startEntity,
} from "../workflows/extensions/__lib/entity.ts"
import { fakeDaemon, writeEntityStatus } from "./fake-daemon.ts"
import { acceptPlanTasks } from "../workflows/extensions/__lib/plan-task-acceptance.ts"
import { loadProjectConfig, prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { shipTask } from "../workflows/extensions/deliverable/ship.ts"
import { submitTask } from "../workflows/extensions/deliverable/submit.ts"
import { setActivity } from "../workflows/extensions/integrations/activity.ts"
import { publishPlan } from "../workflows/extensions/integrations/publication/publish-plan.ts"
import { trackerPublication } from "../workflows/extensions/integrations/publication/tracker-publication.ts"
import { recordResourceIds } from "../workflows/extensions/integrations/resource-ids/resource-ids.ts"
import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { acceptTaskList, kindLabels, linearKindGroup, linearPhases, phaseValues } from "./workflow-phase-fixtures.ts"

/** A plan gate label group: a Task carrying `Gate: Plan` waits for approval of its plan. */
const planGate = {
    appliesTo: ["deliverable"] as ("epic" | "deliverable")[],
    cardinality: "zeroOrMore" as const,
    values: { plan: { name: "Gate: Plan", color: "#000000", description: "" } },
}

const tools = workflowMcpCatalog("github", "linear")
const repository = { owner: "alex", repo: "example" }
const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}
const text = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] })
const github = { trackedPublishing: { projectTrusted: false } }

/**
 * A git repository with a started Task #23 on its branch, a GitHub or Linear tracker, and the GitHub forge; `local`
 * makes the Task a local one, with no tracker item.
 */
async function fixture(
    tracker: "github" | "linear" | "local" = "github",
    options: { phase?: boolean; gate?: boolean } = {},
) {
    const root = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "workflow-steps-")))
    const git = (...args: string[]) =>
        cp.execFileSync("git", args, { cwd: root, encoding: "utf8", stdio: "pipe" }).trim()
    git("init", "-q", "-b", "main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    git("add", ".gitignore")
    git("commit", "-qm", "initial")
    git("branch", "23-example")
    fs.mkdirSync(path.join(root, ".piton"))
    const phase = options.phase ?? true
    writeProjectConfig(root, {
        branchFormat: "identifier-title",
        tracker:
            tracker !== "linear"
                ? {
                      provider: "github",
                      mcpServer: "github",
                      repository,
                      project: { owner: "alex", ownerType: "user", number: 2 },
                      ...(options.gate ? { labels: { groups: { ...kindLabels().groups, gate: planGate } } } : {}),
                      fields: {
                          status: { field: "Status", values: statuses },
                          ...(phase ? { phase: { field: "Phase", values: { ...phaseValues } } } : {}),
                          priority: { scope: "project", field: "Priority", values: ["High"] },
                      },
                  }
                : {
                      provider: "linear",
                      mcpServer: "linear",
                      team: "Engineering",
                      ...(phase ? { phase: linearPhases() } : {}),
                      ...(options.gate
                          ? {
                                labels: {
                                    groups: { kind: linearKindGroup(), gate: { ...planGate, scope: "workspace" } },
                                },
                            }
                          : {}),
                      statuses: { issues: statuses, projects: statuses },
                  },
        forge: { provider: "github", mcpServer: "github", repository },
    })
    prepareArtifactPersistence(root)
    const prefix = { github: "23", linear: "ENG-23", local: "20261201" }[tracker]
    const entityDir = `.piton/.local/tasks/${prefix}-example`
    const directory = path.join(root, entityDir)
    fs.mkdirSync(directory, { recursive: true })
    const record = {
        github: {
            provider: "github",
            repository,
            external: { issueNumber: 23 },
            planComment: { state: "unpublished" },
        },
        linear: {
            provider: "linear",
            resource: "issue",
            external: { issueId: "eng-23-uuid", identifier: "ENG-23" },
            planDocument: { state: "unpublished" },
        },
        local: { provider: "local", createdAt: "2026-12-01T09:00:00Z" },
    }[tracker]
    await startEntity(directory, {
        slug: "example",
        title: "Example",
        entity: "task",
        kind: "refactor",
        parent: { kind: "none" },
        branch: { state: "ready", name: "23-example", start: "main", target: "main", source: "generated" },
        tracker: record,
    } as EntityStatus)
    const finalReview = () => {
        const round = path.join(directory, "reviews", "final-001")
        fs.mkdirSync(round, { recursive: true })
        fs.writeFileSync(path.join(round, "pass.json"), JSON.stringify({ kind: "review" }))
        fs.writeFileSync(path.join(round, "outcome.json"), JSON.stringify({ exitCode: 0, signoff: "approved" }))
    }
    return {
        root,
        git,
        entityDir,
        directory,
        finalReview,
        cleanup: () => fs.rmSync(root, { recursive: true, force: true }),
    }
}

const field = (call: { arguments: Record<string, unknown> }) =>
    (call.arguments.updated_field as { name: string; value: string | null } | undefined) ?? undefined

describe("workflow step tools", () => {
    describe("set_activity", () => {
        it("writes In Progress and the Phase together, with no read first", async () => {
            const f = await fixture()
            try {
                const result = await setActivity(f.root, { entityDir: f.entityDir, activity: "execution" }, tools)
                assert.ok(result.state === "ready")
                assert.deepEqual(result.next.map(field), [
                    { name: "Status", value: "In Progress" },
                    { name: "Phase", value: "Execution" },
                ])
                assert.equal(result.next[0].arguments.issue_number, 23)
                // The daemon keeps the state the writes set, as this session's intent.
                const item = fakeDaemon.source(f.root).items.get("github:alex/example#23")
                assert.deepEqual(item?.status?.value, { kind: "lifecycle", lifecycle: "in_progress" })
                assert.equal(item?.phase?.value, "execution")
                assert.deepEqual(item?.status?.source, { kind: "intent", session: 1 })
            } finally {
                f.cleanup()
            }
        })

        it("writes only Status when Phase isn't configured", async () => {
            const f = await fixture("github", { phase: false })
            try {
                const result = await setActivity(f.root, { entityDir: f.entityDir, activity: "planning" }, tools)
                assert.ok(result.state === "ready")
                assert.deepEqual(result.next.map(field), [{ name: "Status", value: "In Progress" }])
                assert.equal(fakeDaemon.source(f.root).items.get("github:alex/example#23")?.phase, undefined)
            } finally {
                f.cleanup()
            }
        })

        it("has nothing to write for a local Task", async () => {
            const f = await fixture("local")
            try {
                const result = await setActivity(f.root, { entityDir: f.entityDir, activity: "execution" }, tools)
                assert.deepEqual(result, { state: "ready", next: [] })
            } finally {
                f.cleanup()
            }
        })

        it("asks Linear for the label facts, then saves Status and the Phase label in one write", async () => {
            const f = await fixture("linear")
            try {
                const asked = await setActivity(f.root, { entityDir: f.entityDir, activity: "selfReview" }, tools)
                assert.ok(asked.state === "readRequired" && asked.also?.[0].startsWith("labels"))
                const catalog = [
                    { id: "phase", name: "Phase", isGroup: true, groupType: "singleSelect" as const },
                    { id: "planning", name: "Planning", isGroup: false, parentId: "phase" },
                    { id: "execution", name: "Execution", isGroup: false, parentId: "phase" },
                    { id: "self", name: "Self-Review", isGroup: false, parentId: "phase" },
                ]
                const result = await setActivity(
                    f.root,
                    {
                        entityDir: f.entityDir,
                        activity: "selfReview",
                        labels: { catalog, applied: ["execution", "other"] },
                    },
                    tools,
                )
                assert.ok(result.state === "ready")
                assert.deepEqual(result.next, [
                    {
                        tool: "mcp__linear__save_issue",
                        arguments: { id: "eng-23-uuid", state: "In Progress", labels: ["other", "self"] },
                    },
                ])
            } finally {
                f.cleanup()
            }
        })
    })

    describe("publish_plan", () => {
        it("reads plan.md and returns the first publication with its record", async () => {
            const f = await fixture()
            try {
                const missing = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.match(missing.state === "stop" ? missing.reason : "", /plan\.md doesn't exist/)
                fs.writeFileSync(
                    path.join(f.directory, "plan.md"),
                    "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                )
                const result = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(result.state === "ready")
                assert.equal(result.next.length, 1)
                assert.equal(result.next[0].tool, "mcp__github__add_issue_comment")
                assert.deepEqual(result.next[0].record, {
                    tool: "record_tracker_publication",
                    arguments: { entityDir: f.entityDir },
                })
            } finally {
                f.cleanup()
            }
        })

        it("called again before its create ran, reads the comments and returns the same create", async () => {
            const f = await fixture()
            try {
                fs.writeFileSync(
                    path.join(f.directory, "plan.md"),
                    "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                )
                const first = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(first.state === "ready")
                // A repeat call before the create ran asks for the comment pages, a list, instead of stopping.
                const asked = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(asked.state === "readRequired", JSON.stringify(asked))
                assert.equal(asked.reads[0].as, "published")
                assert.equal(asked.reads[0].list, true)
                const pages = (body: unknown[]) =>
                    asked.reads.map(({ as: _as, list: _list, ...read }) => ({ ...read, response: body }))
                const absent = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published: pages([]) } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(absent.state === "ready", JSON.stringify(absent))
                // The same create: same body, same token, with its record.
                assert.deepEqual(absent.next[0].arguments, first.next[0].arguments)
                assert.deepEqual(absent.next[0].record, first.next[0].record)

                const url = "https://github.com/alex/example/issues/23#issuecomment-99"
                const landed = { id: 99, html_url: url, body: first.next[0].arguments.body }
                const found = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published: pages([landed]) } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(found.state === "ready" && found.next.length === 0, JSON.stringify(found))
                assert.ok(found.then?.includes(url))
            } finally {
                f.cleanup()
            }
        })

        it("reads the issue's labels on a first publication and reports the plan gate, never on an update", async () => {
            const f = await fixture("github", { gate: true })
            try {
                const plan = path.join(f.directory, "plan.md")
                fs.writeFileSync(plan, "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n")
                // Before anything is posted, it asks for the issue's fresh labels.
                const asked = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(asked.state === "readRequired", JSON.stringify(asked))
                assert.deepEqual(
                    asked.reads.map((read) => [read.as, read.arguments.method]),
                    [["labels", "get"]],
                )
                const { as: _as, ...read } = asked.reads[0]
                const labelsRead = (names: string[]) => ({
                    ...read,
                    response: text({ number: 23, labels: names.map((name) => ({ name })) }),
                })
                const marked = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { labels: labelsRead(["Gate: Plan"]) } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(marked.state === "ready", JSON.stringify(marked))
                assert.deepEqual(marked.facts, { gate: { gate: "awaitApproval", label: "Gate: Plan" } })

                // Published: an update asks for no labels and reports no gate, even with the label still set.
                const create = marked.next[0]
                const url = "https://github.com/alex/example/issues/23#issuecomment-99"
                await trackerPublication(
                    f.root,
                    {
                        entityDir: f.entityDir,
                        action: "record",
                        evidence: {
                            tool: create.tool,
                            arguments: create.arguments,
                            response: { id: 99, html_url: url },
                        },
                    },
                    tools,
                    github.trackedPublishing,
                )
                fs.writeFileSync(plan, "# Plan\n\n## Overview\n\nDo it well.\n\n## Steps\n\nOne.\n")
                const update = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(update.state === "readRequired")
                assert.deepEqual(
                    update.reads.map((r) => r.as),
                    ["published"],
                )
            } finally {
                f.cleanup()
            }
        })

        it("on Linear, asks for the label facts and decides the gate from the catalog", async () => {
            const f = await fixture("linear", { gate: true })
            try {
                fs.writeFileSync(
                    path.join(f.directory, "plan.md"),
                    "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                )
                const asked = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(asked.state === "readRequired" && asked.also?.[0].startsWith("labels"), JSON.stringify(asked))
                const catalog = [{ id: "gate-plan", name: "Gate: Plan", isGroup: false }]
                const marked = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, labels: { catalog, applied: ["gate-plan"] } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(marked.state === "ready", JSON.stringify(marked))
                assert.deepEqual(marked.facts, { gate: { gate: "awaitApproval", label: "Gate: Plan" } })
            } finally {
                f.cleanup()
            }
        })

        it("asks no labels and reports no gate for a parent's plan, even in a gated project", async () => {
            const f = await fixture("github", { gate: true })
            try {
                // The Task becomes an Epic: its plan waits for acceptance, never a gate.
                const status = await readEntityStatus(f.directory)
                if (status.entity !== "task") throw new Error("a Task")
                const { kind: _kind, branch: _branch, parent: _parent, ...epic } = status
                // An Epic lives under epics/: the Task's record moves there, as conversion moves it.
                const epicDir = path.join(f.root, ".piton/.local/epics/23-example")
                fs.mkdirSync(epicDir, { recursive: true })
                await moveEntity(await readEntity(f.directory), epicDir, {
                    ...epic,
                    entity: "epic",
                    base: "main",
                } as EntityStatus)
                const source = "# Epic\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n"
                fs.writeFileSync(path.join(epicDir, "epic.md"), source)
                await acceptTaskList(epicDir, source)
                const entityDir = path.relative(f.root, epicDir)
                const result = await publishPlan(f.root, { entityDir }, tools, github.trackedPublishing)
                assert.ok(result.state === "ready" && result.facts === undefined, JSON.stringify(result))
            } finally {
                f.cleanup()
            }
        })

        it("asks no labels and reports no gate for a parent Task's plan, even in a gated project", async () => {
            const f = await fixture("github", { gate: true })
            try {
                // Accepting a list of subtasks turns the Task into a parent Task, whose plan waits for acceptance.
                const source =
                    "# Plan\n\n## Overview\n\nSplit.\n\n## Subtasks\n\n### Parse\n\n**Kind:** `feature`\n**Summary:** Parse.\n\nParse it.\n"
                fs.writeFileSync(path.join(f.directory, "plan.md"), source)
                const round = path.join(f.directory, "reviews", "plan-001")
                fs.mkdirSync(round, { recursive: true })
                fs.writeFileSync(path.join(round, "pass.json"), JSON.stringify({ kind: "review" }))
                fs.writeFileSync(path.join(round, "outcome.json"), JSON.stringify({ exitCode: 0, signoff: "approved" }))
                fs.writeFileSync(path.join(round, "candidate.md"), source)
                await acceptPlanTasks(f.directory, { root: f.root, projectConfig: loadProjectConfig(f.root) })
                assert.equal((await readEntityStatus(f.directory)).entity, "parentTask")
                const result = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(result.state === "ready" && result.facts === undefined, JSON.stringify(result))
            } finally {
                f.cleanup()
            }
        })

        it("reports an unmarked Task's gate as continue, and asks for no labels without a plan gate", async () => {
            const gated = await fixture("github", { gate: true })
            const plain = await fixture("github")
            try {
                for (const f of [gated, plain])
                    fs.writeFileSync(
                        path.join(f.directory, "plan.md"),
                        "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                    )
                const asked = await publishPlan(
                    gated.root,
                    { entityDir: gated.entityDir },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(asked.state === "readRequired")
                const { as: _as, ...read } = asked.reads[0]
                const unmarked = await publishPlan(
                    gated.root,
                    { entityDir: gated.entityDir, reads: { labels: { ...read, response: text({ labels: [] }) } } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(unmarked.state === "ready")
                assert.equal(unmarked.facts?.gate.gate, "continue")
                // Without a plan gate the first call publishes at once, with no gate.
                const direct = await publishPlan(
                    plain.root,
                    { entityDir: plain.entityDir },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(direct.state === "ready" && direct.facts === undefined, JSON.stringify(direct))
            } finally {
                gated.cleanup()
                plain.cleanup()
            }
        })

        it("ignores published reads given with a first publication", async () => {
            const f = await fixture()
            try {
                fs.writeFileSync(
                    path.join(f.directory, "plan.md"),
                    "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                )
                const published = [
                    { tool: "mcp__github__issue_read", arguments: { method: "get_comments" }, response: [] },
                ]
                const first = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published } },
                    tools,
                    github.trackedPublishing,
                )
                assert.equal(first.state, "ready", JSON.stringify(first))
            } finally {
                f.cleanup()
            }
        })

        it("stops when the comments show the publication twice", async () => {
            const f = await fixture()
            try {
                fs.writeFileSync(
                    path.join(f.directory, "plan.md"),
                    "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n",
                )
                const first = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(first.state === "ready")
                const asked = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(asked.state === "readRequired")
                const body = first.next[0].arguments.body
                const comment = (id: number) => ({
                    id,
                    html_url: `https://github.com/alex/example/issues/23#issuecomment-${id}`,
                    body,
                })
                const published = asked.reads.map(({ as: _as, list: _list, ...read }) => ({
                    ...read,
                    response: [comment(98), comment(99)],
                }))
                const twice = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published } },
                    tools,
                    github.trackedPublishing,
                )
                assert.equal(twice.state, "stop")
            } finally {
                f.cleanup()
            }
        })

        it("updates a published plan from its reads, passed back under their key, with the summary note", async () => {
            const f = await fixture()
            try {
                const plan = path.join(f.directory, "plan.md")
                fs.writeFileSync(plan, "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n")
                const first = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(first.state === "ready")
                const create = first.next[0]
                const url = "https://github.com/alex/example/issues/23#issuecomment-99"
                await trackerPublication(
                    f.root,
                    {
                        entityDir: f.entityDir,
                        action: "record",
                        evidence: {
                            tool: create.tool,
                            arguments: create.arguments,
                            response: { id: 99, html_url: url },
                        },
                    },
                    tools,
                    github.trackedPublishing,
                )
                fs.writeFileSync(plan, "# Plan\n\n## Overview\n\nDo it well.\n\n## Steps\n\nOne.\n")

                const asked = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(asked.state === "readRequired")
                assert.ok(asked.also?.[0].startsWith("summary"))
                // The agent passes each read with its response under the read's `as` key, as core.md says.
                const published = asked.reads.map(({ as: _as, list: _list, ...read }) => ({
                    ...read,
                    response: [{ id: 99, html_url: url, body: create.arguments.body }],
                }))
                const key = asked.reads[0].as
                const update = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { [key]: published }, summary: "Do it well." },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(update.state === "ready", JSON.stringify(update))
                assert.equal(update.next[0].arguments.comment_id, 99)
                // The update's record returns the note: the reply says so, instead of leaving it to a probe.
                assert.ok(update.then?.includes("`mutation`"))
                assert.deepEqual(update.next[0].record, {
                    tool: "record_tracker_publication",
                    arguments: { entityDir: f.entityDir },
                })

                // The update lands and its record returns the note to post; the note is left unposted.
                const recorded = await trackerPublication(
                    f.root,
                    {
                        entityDir: f.entityDir,
                        action: "record",
                        evidence: {
                            tool: update.next[0].tool,
                            arguments: update.next[0].arguments,
                            response: { id: 99, html_url: url },
                        },
                    },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(recorded.state === "mutation-needed")
                const note = recorded.mutation
                // Called again with the note pending: it asks for the comments, then returns the same note.
                const pending = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.ok(pending.state === "readRequired", JSON.stringify(pending))
                assert.equal(pending.reads[0].list, true)
                const pages = (body: unknown[]) =>
                    pending.reads.map(({ as: _as, list: _list, ...read }) => ({ ...read, response: body }))
                const comment = { id: 99, html_url: url, body: update.next[0].arguments.body }
                const again = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published: pages([comment]) } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(again.state === "ready", JSON.stringify(again))
                assert.deepEqual(again.next[0].arguments, note.arguments)
                // With the note on the issue, there's nothing to run.
                const posted = { id: 100, html_url: `${url}0`, body: note.arguments.body }
                const done = await publishPlan(
                    f.root,
                    { entityDir: f.entityDir, reads: { published: pages([comment, posted]) } },
                    tools,
                    github.trackedPublishing,
                )
                assert.ok(done.state === "ready" && done.next.length === 0, JSON.stringify(done))
            } finally {
                f.cleanup()
            }
        })
    })

    describe("submit_task", () => {
        it("asks for the issue read, refuses without a final review, then returns push, create, and In Review", async () => {
            const f = await fixture()
            try {
                fs.writeFileSync(
                    path.join(f.directory, "result.md"),
                    "## Overview\n\nDelivered.\n\n## Changes\n\nOne.\n",
                )
                const asked = await submitTask(f.root, { entityDir: f.entityDir }, tools)
                assert.ok(asked.state === "readRequired")
                assert.deepEqual(asked.reads[0].arguments, { method: "get", ...repository, issue_number: 23 })
                const issue = {
                    tool: "mcp__github__issue_read",
                    arguments: { method: "get", ...repository, issue_number: 23 },
                    response: text({ number: 23, title: "Example", body: "Request." }),
                }
                const refused = await submitTask(f.root, { entityDir: f.entityDir, reads: { issue } }, tools)
                assert.match(refused.state === "stop" ? refused.reason : "", /finished final review/)

                f.finalReview()
                const result = await submitTask(f.root, { entityDir: f.entityDir, reads: { issue } }, tools)
                assert.ok(result.state === "ready", JSON.stringify(result))
                const [push, create, status, phase] = result.next
                assert.deepEqual(push, { tool: "bash", arguments: { command: "git push origin 23-example" } })
                assert.equal(create.tool, "mcp__github__create_pull_request")
                assert.match(String(create.arguments.body), /Delivered\.[\s\S]*Closes #23/)
                assert.deepEqual(create.record, {
                    tool: "record_resource_creation",
                    arguments: { entityDir: f.entityDir },
                })
                assert.deepEqual(create.retry, { when: "PullRequest.head (invalid)", attempts: 3 })
                assert.deepEqual(
                    [field(status), field(phase)],
                    [
                        { name: "Status", value: "In Review" },
                        { name: "Phase", value: null },
                    ],
                )
            } finally {
                f.cleanup()
            }
        })

        /** A Task whose submit saved the PR intent, and the PR list the repeat call asks for. */
        async function intentSaved() {
            const f = await fixture()
            fs.writeFileSync(path.join(f.directory, "result.md"), "## Overview\n\nDelivered.\n\n## Changes\n\nOne.\n")
            f.finalReview()
            const issue = {
                tool: "mcp__github__issue_read",
                arguments: { method: "get", ...repository, issue_number: 23 },
                response: text({ number: 23, title: "Example", body: "Request." }),
            }
            const first = await submitTask(f.root, { entityDir: f.entityDir, reads: { issue } }, tools)
            assert.ok(first.state === "ready")
            const asked = await submitTask(f.root, { entityDir: f.entityDir }, tools)
            assert.ok(asked.state === "readRequired", JSON.stringify(asked))
            const [read] = asked.reads
            const sha = f.git("rev-parse", "23-example")
            const pr = (number: number, overrides: Record<string, unknown> = {}) => ({
                number,
                html_url: `https://github.com/alex/example/pull/${number}`,
                state: "open",
                merged: false,
                head: { ref: "23-example", sha, repo: { full_name: "alex/example" } },
                base: { ref: "main", repo: { full_name: "alex/example" } },
                ...overrides,
            })
            const repeat = (prs: unknown[]) => {
                const { as: _as, list: _list, ...call } = read
                return submitTask(
                    f.root,
                    { entityDir: f.entityDir, reads: { pullRequests: [{ ...call, response: text(prs) }] } },
                    tools,
                )
            }
            return { f, first, read, pr, repeat, sha }
        }

        it("called again with the intent saved, lists the branch's PRs, a list read", async () => {
            const { f, read } = await intentSaved()
            try {
                assert.equal(read.as, "pullRequests")
                assert.equal(read.list, true)
                assert.equal(read.tool, "mcp__github__list_pull_requests")
                assert.deepEqual(read.arguments, {
                    ...repository,
                    head: "alex:23-example",
                    base: "main",
                    state: "all",
                    perPage: 100,
                    page: 1,
                })
            } finally {
                f.cleanup()
            }
        })

        it("returns the same create when the branch has no PR", async () => {
            const { f, first, repeat } = await intentSaved()
            try {
                assert.ok(first.state === "ready")
                const result = await repeat([])
                assert.ok(result.state === "ready", JSON.stringify(result))
                assert.deepEqual(result.next[0], first.next[0])
                assert.deepEqual(result.next[1].arguments, first.next[1].arguments)
                assert.deepEqual(result.next[1].record, first.next[1].record)
                assert.deepEqual(result.next.slice(2).map(field), [
                    { name: "Status", value: "In Review" },
                    { name: "Phase", value: null },
                ])
            } finally {
                f.cleanup()
            }
        })

        it("records the one open PR that matches, without creating again", async () => {
            const { f, pr, repeat } = await intentSaved()
            try {
                const result = await repeat([pr(7)])
                assert.ok(result.state === "ready", JSON.stringify(result))
                assert.equal(result.next[0].tool, "mcp__github__pull_request_read")
                assert.deepEqual(result.next[0].arguments, { method: "get", ...repository, pullNumber: 7 })
                assert.deepEqual(result.next[0].record, {
                    tool: "record_resource_ids",
                    arguments: { entityDir: f.entityDir },
                })
                assert.ok(!result.next.some((step) => step.tool === "mcp__github__create_pull_request"))
            } finally {
                f.cleanup()
            }
        })

        it("stops for any other PR on the branch: merged, several, or another head commit", async () => {
            const { f, pr, repeat } = await intentSaved()
            try {
                const cases = [
                    [pr(7, { state: "closed", merged: true })],
                    [pr(7), pr(8)],
                    [pr(7, { head: { ref: "23-example", sha: "0".repeat(40), repo: { full_name: "alex/example" } } })],
                ]
                for (const prs of cases) {
                    const result = await repeat(prs)
                    assert.equal(result.state, "stop", JSON.stringify(result))
                }
            } finally {
                f.cleanup()
            }
        })

        it("asks for the next page after a full one", async () => {
            const { f, pr, repeat } = await intentSaved()
            try {
                const full = Array.from({ length: 100 }, (_, index) => pr(index + 1))
                const result = await repeat(full)
                assert.ok(result.state === "readRequired", JSON.stringify(result).slice(0, 300))
                assert.equal(result.reads[0].arguments.page, 2)
            } finally {
                f.cleanup()
            }
        })

        it("stops naming the PR once it's recorded", async () => {
            const { f } = await intentSaved()
            try {
                const url = "https://github.com/alex/example/pull/7"
                await recordResourceIds(f.directory, [
                    {
                        scope: {
                            entity: "23-example",
                            kind: "github-pull-request",
                            mcpServer: "github",
                            repository,
                            head: "23-example",
                            target: "main",
                        },
                        value: { number: 7, url },
                    },
                ])
                const result = await submitTask(f.root, { entityDir: f.entityDir }, tools)
                assert.ok(result.state === "stop" && result.reason.includes(url), JSON.stringify(result))
            } finally {
                f.cleanup()
            }
        })
    })

    describe("ship_task", () => {
        /** A submitted Task with PR #7 recorded; with `part`, a Task in parts whose first part holds the intent. */
        async function submitted(options: { part?: boolean } = {}) {
            const f = await fixture()
            const sha = f.git("rev-parse", "23-example")
            const status = await readEntityStatus(f.directory)
            const forge = { provider: "github", repository, head: "23-example", target: "main" }
            await writeEntityStatus(
                f.directory,
                (options.part
                    ? {
                          ...status,
                          parts: {
                              shipped: [],
                              current: {
                                  state: "working",
                                  branch: "23-example",
                                  forge: { ...forge, title: "First part" },
                              },
                          },
                      }
                    : { ...status, forge }) as never,
            )
            await recordResourceIds(f.directory, [
                {
                    scope: {
                        entity: "23-example",
                        kind: "github-pull-request",
                        mcpServer: "github",
                        repository,
                        head: "23-example",
                        target: "main",
                    },
                    value: { number: 7, url: "https://github.com/alex/example/pull/7" },
                },
            ])
            const pr = (extra: Record<string, unknown>) => ({
                tool: "mcp__github__pull_request_read",
                arguments: { method: "get", ...repository, pullNumber: 7 },
                response: {
                    number: 7,
                    state: "open",
                    draft: false,
                    html_url: "https://github.com/alex/example/pull/7",
                    head: { ref: "23-example", sha, repo: { full_name: "alex/example" } },
                    base: { ref: "main", repo: { full_name: "alex/example" } },
                    merged: false,
                    ...extra,
                },
            })
            return { f, sha, pr }
        }

        it("asks for the PR read, then the commit title, then returns the merge and the read after it", async () => {
            const { f, sha, pr } = await submitted()
            try {
                const asked = await shipTask(f.root, { entityDir: f.entityDir }, tools)
                assert.ok(asked.state === "readRequired")
                assert.deepEqual(asked.reads[0].arguments, { method: "get", ...repository, pullNumber: 7 })
                const title = await shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: pr({}) } }, tools)
                assert.ok(title.state === "readRequired" && title.also?.[0].startsWith("commitTitle"))
                const merge = await shipTask(
                    f.root,
                    { entityDir: f.entityDir, reads: { pullRequest: pr({}) }, commitTitle: "refactor: example (#7)" },
                    tools,
                )
                assert.ok(merge.state === "ready")
                assert.equal(merge.next[0].tool, "mcp__github__merge_pull_request")
                assert.equal(merge.next[0].arguments.expectedHeadSha, sha)
                assert.equal(merge.next[0].arguments.commit_title, "refactor: example (#7)")
                assert.equal(merge.next[1].tool, "mcp__github__pull_request_read")
            } finally {
                f.cleanup()
            }
        })

        it("finishes a merged PR: Done with Phase cleared, the unblocked report, cleanup, and session analysis", async () => {
            const { f, pr } = await submitted()
            try {
                const merged = pr({ merged: true, state: "closed", merged_at: "2026-12-04T10:00:00Z" })
                const result = await shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: merged } }, tools)
                assert.ok(result.state === "ready", JSON.stringify(result))
                assert.deepEqual(
                    result.next.map((call) => field(call) ?? call.tool),
                    [
                        { name: "Status", value: "Done" },
                        { name: "Phase", value: null },
                        "read_blocked_items",
                        "cleanup_delivery_branch",
                        "inspect_session_analysis",
                    ],
                )
                assert.deepEqual(result.next[3].arguments, { entityDir: f.entityDir, evidence: merged })
                // The daemon keeps the PR merged and the issue Done with no Phase, as the tool set them.
                const source = fakeDaemon.source(f.root)
                assert.equal(source.pullRequests.find((pull) => pull.number === 7)?.state?.value, "merged")
                const item = source.items.get("github:alex/example#23")
                assert.deepEqual(item?.status?.value, { kind: "lifecycle", lifecycle: "done" })
                assert.equal(item?.phase?.value, null)
            } finally {
                f.cleanup()
            }
        })

        it("records a merged part and returns it to In Progress and Execution, never Done or cleanup", async () => {
            const { f, pr } = await submitted({ part: true })
            try {
                const merged = pr({ merged: true, state: "closed", merged_at: "2026-12-04T10:00:00Z" })
                const result = await shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: merged } }, tools)
                assert.ok(result.state === "ready", JSON.stringify(result))
                assert.deepEqual(
                    result.next.map((call) => field(call) ?? call.tool),
                    [
                        "record_task_part",
                        { name: "Status", value: "In Progress" },
                        { name: "Phase", value: "Execution" },
                    ],
                )
                assert.deepEqual(result.next[0].arguments, { entityDir: f.entityDir, evidence: merged })
            } finally {
                f.cleanup()
            }
        })

        it("stops when the PR doesn't match what was recorded", async () => {
            const { f, pr } = await submitted()
            try {
                const result = await shipTask(
                    f.root,
                    {
                        entityDir: f.entityDir,
                        reads: {
                            pullRequest: pr({
                                head: { ref: "other", sha: "0".repeat(40), repo: { full_name: "alex/example" } },
                            }),
                        },
                    },
                    tools,
                )
                assert.equal(result.state, "stop")
            } finally {
                f.cleanup()
            }
        })
    })
})
