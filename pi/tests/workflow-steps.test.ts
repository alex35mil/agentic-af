import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { readEntityStatus, writeEntityStatus } from "../workflows/extensions/__lib/entity.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { shipTask } from "../workflows/extensions/deliverable/ship.ts"
import { submitTask } from "../workflows/extensions/deliverable/submit.ts"
import { setActivity } from "../workflows/extensions/integrations/activity.ts"
import { publishPlan } from "../workflows/extensions/integrations/publication/publish-plan.ts"
import { trackerPublication } from "../workflows/extensions/integrations/publication/tracker-publication.ts"
import { recordResourceIds } from "../workflows/extensions/integrations/resource-ids/resource-ids.ts"
import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { linearPhases, phaseValues } from "./workflow-phase-fixtures.ts"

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
function fixture(tracker: "github" | "linear" | "local" = "github", options: { phase?: boolean } = {}) {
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
    fs.writeFileSync(
        path.join(directory, "metadata.json"),
        JSON.stringify({
            slug: "example",
            title: "Example",
            entity: "task",
            kind: "refactor",
            parent: { kind: "none" },
            branch: { state: "ready", name: "23-example", start: "main", target: "main", source: "generated" },
            tracker: record,
        }),
    )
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
        it("writes In Progress and the Phase together, with no read first", () => {
            const f = fixture()
            try {
                const result = setActivity(f.root, { entityDir: f.entityDir, activity: "execution" }, tools)
                assert.ok(result.state === "ready")
                assert.deepEqual(result.next.map(field), [
                    { name: "Status", value: "In Progress" },
                    { name: "Phase", value: "Execution" },
                ])
                assert.equal(result.next[0].arguments.issue_number, 23)
            } finally {
                f.cleanup()
            }
        })

        it("writes only Status when Phase isn't configured", () => {
            const f = fixture("github", { phase: false })
            try {
                const result = setActivity(f.root, { entityDir: f.entityDir, activity: "planning" }, tools)
                assert.ok(result.state === "ready")
                assert.deepEqual(result.next.map(field), [{ name: "Status", value: "In Progress" }])
            } finally {
                f.cleanup()
            }
        })

        it("has nothing to write for a local Task", () => {
            const f = fixture("local")
            try {
                const result = setActivity(f.root, { entityDir: f.entityDir, activity: "execution" }, tools)
                assert.deepEqual(result, { state: "ready", next: [] })
            } finally {
                f.cleanup()
            }
        })

        it("asks Linear for the label facts, then saves Status and the Phase label in one write", () => {
            const f = fixture("linear")
            try {
                const asked = setActivity(f.root, { entityDir: f.entityDir, activity: "selfReview" }, tools)
                assert.ok(asked.state === "readRequired" && asked.also?.[0].startsWith("labels"))
                const catalog = [
                    { id: "phase", name: "Phase", isGroup: true, groupType: "singleSelect" as const },
                    { id: "planning", name: "Planning", isGroup: false, parentId: "phase" },
                    { id: "execution", name: "Execution", isGroup: false, parentId: "phase" },
                    { id: "self", name: "Self-Review", isGroup: false, parentId: "phase" },
                ]
                const result = setActivity(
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
            const f = fixture()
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
                // The prepare saved pending state, so a second call needs recovery, never a duplicate create.
                const again = await publishPlan(f.root, { entityDir: f.entityDir }, tools, github.trackedPublishing)
                assert.match(again.state === "stop" ? again.reason : "", /recover_tracker_publication/)
            } finally {
                f.cleanup()
            }
        })

        it("updates a published plan from its reads, passed back under their key, with the summary note", async () => {
            const f = fixture()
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
                const published = asked.reads.map(({ as: _as, ...read }) => ({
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
                assert.deepEqual(update.next[0].record, {
                    tool: "record_tracker_publication",
                    arguments: { entityDir: f.entityDir },
                })
            } finally {
                f.cleanup()
            }
        })
    })

    describe("submit_task", () => {
        it("asks for the issue read, refuses without a final review, then returns push, create, and In Review", async () => {
            const f = fixture()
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
                // The intent is saved: a second submit investigates instead of creating a replacement.
                const again = await submitTask(f.root, { entityDir: f.entityDir, reads: { issue } }, tools)
                assert.match(again.state === "stop" ? again.reason : "", /PR intent already exists/)
            } finally {
                f.cleanup()
            }
        })
    })

    describe("ship_task", () => {
        /** A submitted Task with PR #7 recorded; with `part`, a Task in parts whose first part holds the intent. */
        async function submitted(options: { part?: boolean } = {}) {
            const f = fixture()
            const sha = f.git("rev-parse", "23-example")
            const status = readEntityStatus(f.directory)
            const forge = { provider: "github", repository, head: "23-example", target: "main" }
            writeEntityStatus(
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
                const asked = shipTask(f.root, { entityDir: f.entityDir }, tools)
                assert.ok(asked.state === "readRequired")
                assert.deepEqual(asked.reads[0].arguments, { method: "get", ...repository, pullNumber: 7 })
                const title = shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: pr({}) } }, tools)
                assert.ok(title.state === "readRequired" && title.also?.[0].startsWith("commitTitle"))
                const merge = shipTask(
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
                const result = shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: merged } }, tools)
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
            } finally {
                f.cleanup()
            }
        })

        it("records a merged part and returns it to In Progress and Execution, never Done or cleanup", async () => {
            const { f, pr } = await submitted({ part: true })
            try {
                const merged = pr({ merged: true, state: "closed", merged_at: "2026-12-04T10:00:00Z" })
                const result = shipTask(f.root, { entityDir: f.entityDir, reads: { pullRequest: merged } }, tools)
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
                const result = shipTask(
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
