import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { githubReads, linearReads } from "./workflow-issue-reads-fixture.ts"
import { kindLabels, linearKindGroup, linearPhases, phaseValues } from "./workflow-phase-fixtures.ts"
import { acceptPlanTasks } from "../workflows/extensions/__lib/plan-task-acceptance.ts"
import { readEntity, readEntityStatus } from "../workflows/extensions/__lib/entity.ts"
import { fakeDaemon, writeEntityStatus, writeRawStatus } from "./fake-daemon.ts"
import {
    planAcceptance,
    planTaskList,
    parsePlanBranching,
    parsePlanTasks,
    taskListDifference,
    writeUmbrellaBranch,
} from "../workflows/extensions/__lib/plan-tasks.ts"
import { loadProjectConfig, prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { initializeEntity } from "../workflows/extensions/init/entity.ts"
import { restoreEpic, restoreEpicPlanSource } from "../workflows/extensions/init/restore.ts"
import {
    renderProviderBody,
    restoreProviderSource,
} from "../workflows/extensions/integrations/publication/projection.ts"
import {
    childMoves,
    type PlanTaskIssueStep,
    type GitHubPlanChild,
    type LinearPlanChild,
    orderLinearPlanTaskIssues,
    planChildOrder,
    reconcilePlanTaskIssues,
    recordPlanTaskIssue,
} from "../workflows/extensions/integrations/plan-tasks/issues.ts"
import { inspectTaskDesign, recordTaskDesign } from "../workflows/extensions/integrations/plan-tasks/task-design.ts"
import { syncPlanTaskBlockers } from "../workflows/extensions/integrations/plan-tasks/blockers.ts"
import { processPlanTasks } from "../workflows/extensions/integrations/plan-tasks/process.ts"

const repository = { owner: "example", repo: "app" }
const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}
const tools = workflowMcpCatalog("github", "linear")

function git(cwd: string, ...args: string[]) {
    return cp.execFileSync("git", args, { cwd, encoding: "utf-8" }).trim()
}

async function repo(tracker: "github" | "linear", labels?: unknown) {
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "plan-task-issues-"))
    git(root, "init", "-qb", "main")
    git(root, "config", "user.email", "test@example.com")
    git(root, "config", "user.name", "Test")
    fs.writeFileSync(path.join(root, ".gitignore"), "/.piton/.local\n")
    git(root, "add", ".")
    git(root, "commit", "-qm", "base")
    fs.mkdirSync(path.join(root, ".piton"))
    writeProjectConfig(root, {
        branchFormat: "identifier-title",
        tracker:
            tracker === "github"
                ? {
                      provider: "github",
                      mcpServer: "github",
                      repository,
                      project: { owner: "example", ownerType: "user", number: 3 },
                      labels: labels ?? kindLabels(),
                      fields: {
                          status: { field: "Status", values: statuses },
                          phase: { field: "Phase", values: { ...phaseValues } },
                          priority: { scope: "project", field: "Priority", values: ["High", "Low"] },
                      },
                  }
                : {
                      provider: "linear",
                      mcpServer: "linear",
                      team: "Engineering",
                      phase: linearPhases(),
                      ...(labels ? { labels } : {}),
                      statuses: { issues: statuses, projects: statuses },
                  },
        forge: { provider: "github", mcpServer: "github", repository },
    })
    prepareArtifactPersistence(root)
    const epic = await initializeEntity(
        {
            entity: "epic",
            title: "Rollout",
            slug: "rollout",
            request: "Roll out",
            object:
                tracker === "github"
                    ? { issueNumber: 10, issueUrl: "https://github.com/example/app/issues/10" }
                    : {
                          projectId: "project-uuid",
                          projectUrl: "https://linear.app/example/project/rollout",
                          createdAt: "2026-10-01T09:00:00.000Z",
                      },
        },
        { cwd: root },
    )
    const epicPath = path.join(root, epic.directory, "epic.md")
    // Writes epic.md with its relation and Task list accepted, as accept_plan_tasks leaves it.
    const write = async (content: string) => {
        fs.writeFileSync(epicPath, content)
        const status = await readEntityStatus(path.join(root, epic.directory))
        await writeEntityStatus(path.join(root, epic.directory), {
            ...status,
            accepted: planAcceptance(content, "epic"),
        } as typeof status)
    }
    // The name an umbrella branch would take, for plans that name one.
    return { root, directory: epic.directory, epicPath, branch: path.basename(epic.directory), write }
}

/**
 * A standalone parent Task in `root`: issue #20 or ENG-20, with plan.md's `## Subtasks` accepted. `write` replaces the
 * plan and its accepted list, as accept_plan_tasks leaves them.
 */
async function parentTask(root: string, provider: "github" | "linear") {
    const task = await initializeEntity(
        {
            entity: "task",
            title: "Split",
            slug: "split",
            request: "Split the work.",
            kind: "feature",
            reads:
                provider === "github"
                    ? githubReads({ number: 20, repository })
                    : linearReads({ identifier: "ENG-20", uuid: "eng-20-uuid" }),
        },
        { cwd: root, tools },
    )
    const taskDir = path.join(root, task.directory)
    const planPath = path.join(taskDir, "plan.md")
    const write = async (content: string) => {
        fs.writeFileSync(planPath, content)
        const roundDir = path.join(taskDir, "reviews", "plan-001")
        fs.mkdirSync(roundDir, { recursive: true })
        fs.writeFileSync(path.join(roundDir, "pass.json"), JSON.stringify({ kind: "verification", of: 1 }))
        fs.writeFileSync(path.join(roundDir, "outcome.json"), JSON.stringify({ exitCode: 0, signoff: "approved" }))
        fs.writeFileSync(path.join(roundDir, "candidate.md"), content)
        await acceptPlanTasks(taskDir, { root, projectConfig: loadProjectConfig(root) })
    }
    return { directory: task.directory, planPath, write }
}
const subtasks = (...sections: string[]) => `# Plan\n\n## Overview\n\nSplit.\n\n## Subtasks\n\n${sections.join("\n")}`

// `extra` holds the optional `**Labels:**` and `**Status:**` lines. Only an untagged Task carries its design.
const section = (title: string, marker?: string, extra = "") =>
    `### ${marker ? `[${marker}] ` : ""}${title}\n\n**Kind:** \`feature\`\n${extra}**Summary:** ${title} summary.\n` +
    (marker ? "" : `\n${title} outcome.\n`)
const plan = (...sections: string[]) => `# Epic\n\n## Overview\n\nPlan.\n\n## Tasks\n\n${sections.join("\n")}`
// A queued GitHub sub-issue; its numeric issue ID is derived from the number.
const child = (marker: string, title: string, facts: Partial<GitHubPlanChild> = {}): GitHubPlanChild => ({
    marker,
    issueId: 1000 + Number(marker.slice(1)),
    title,
    onBoard: true,
    closed: false,
    status: "Todo",
    priority: "High",
    ...facts,
})
const linearChild = (marker: string, title: string, facts: Partial<LinearPlanChild> = {}): LinearPlanChild => ({
    marker,
    uuid: `uuid-${marker}`,
    title,
    status: "Todo",
    priority: "High",
    ...facts,
})
const github = (...issues: GitHubPlanChild[]) => ({ provider: "github" as const, issues })
const linear = (...issues: LinearPlanChild[]) => ({ provider: "linear" as const, issues })
// `complete` names the follow-up tools (Linear ordering first, then the graph sync), the Tasks still open, and the
// queued ones that can start. These fixtures have no blockers, so every queued open Task can start, with its read.
type Open = { title: string; marker: string; lifecycle: string }[]
const todo = (...tasks: [marker: string, title: string][]): Open =>
    tasks.map(([marker, title]) => ({ title, marker, lifecycle: "todo" }))
const queued = (open: Open) => open.filter((task) => task.lifecycle === "backlog" || task.lifecycle === "todo")
const githubComplete = (entityDir: string, open: Open = [], repository = { owner: "example", repo: "app" }) => ({
    state: "complete",
    next: [{ tool: "sync_plan_task_blockers", entityDir }],
    open,
    startable: queued(open).map(({ title, marker }) => ({
        title,
        marker,
        read: {
            tool: "mcp__github__issue_read",
            arguments: { method: "get", ...repository, issue_number: Number(marker.slice(1)) },
        },
    })),
})
const linearComplete = (entityDir: string, open: Open = []) => ({
    state: "complete",
    next: [
        { tool: "order_linear_plan_task_issues", entityDir },
        { tool: "sync_plan_task_blockers", entityDir },
    ],
    open,
    startable: queued(open).map(({ title, marker }) => ({
        title,
        marker,
        read: { tool: "mcp__linear__get_issue", arguments: { id: marker } },
    })),
})

describe("Epic Task format", () => {
    it("parses a tagged Task's summary and an untagged Task's multi-paragraph design as one Task each", async () => {
        const tasks = parsePlanTasks(
            [
                "# Epic",
                "",
                "### Not a Task",
                "",
                "Context.",
                "",
                "## Tasks",
                "",
                "### [#12] Build the parser",
                "",
                "**Kind:** `bugfix`",
                "**Summary:** Parse the input.",
                "",
                "### Wire the CLI",
                "",
                "**Kind:** `chore`",
                "**Summary:** Expose the parser.",
                "",
                "Status: a design paragraph that reads like a field.",
                "",
                "First paragraph.",
                "",
                "1. nested",
                "2. list",
                "",
                "```markdown",
                "### Not a heading",
                "## Not a section",
                "```",
                "",
                "## Delivery",
                "",
                "Not part of a Task.",
            ].join("\n"),
            "epic",
        )
        assert.deepEqual(tasks[0], {
            issue: "tagged",
            title: "Build the parser",
            marker: "#12",
            kind: "bugfix",
            labels: {},
            blockedBy: [],
            summary: "Parse the input.",
            canceled: false,
        })
        assert.equal(tasks[1].issue, "pending")
        assert.equal(tasks[1].summary, "Expose the parser.")
        assert.match(
            tasks[1].issue === "pending" ? tasks[1].design : "",
            /^Status: a design[\s\S]*First paragraph\.[\s\S]*### Not a heading[\s\S]*```$/,
        )
    })

    it("rejects malformed Tasks", async () => {
        assert.throws(() => parsePlanTasks(plan("### A\n\nNo kind.\n"), "epic"), /first body line must be ``\*\*Kind/)
        assert.throws(
            () => parsePlanTasks(plan("### A\n\n**Kind:** `epic`\n**Summary:** A.\n\nText.\n"), "epic"),
            /invalid Kind/,
        )
        assert.throws(
            () => parsePlanTasks(plan("### A\n\n**Kind:** chore\n**Summary:** A.\n\nText.\n"), "epic"),
            /one code span/,
        )
        assert.throws(() => parsePlanTasks(plan("### A\n\n**Kind:** `chore`\n\nText.\n"), "epic"), /needs a one-line/)
        assert.throws(
            () => parsePlanTasks(plan("### A\n\n**Kind:** `chore`\n**Summary:**\n\nText.\n"), "epic"),
            /needs a one-line/,
        )
        assert.throws(
            () => parsePlanTasks(plan("### A\n\n**Kind:** `chore`\n**Summary:** A.\n"), "epic"),
            /design after `\*\*Summary:\*\*` is empty/,
        )
        // A tagged Task's design lives in its issue; the Epic keeps only the summary.
        assert.throws(
            () => parsePlanTasks(plan("### [#1] A\n\n**Kind:** `chore`\n**Summary:** A.\n\nOld design.\n"), "epic"),
            /design belongs in the Task issue/,
        )
        assert.throws(
            () => parsePlanTasks(plan(section("A", undefined, "**Status:** `canceled`\n")), "epic"),
            /already has an issue/,
        )
        assert.throws(
            () => parsePlanTasks(plan(section("A", "#1", "**Status:** `done`\n")), "epic"),
            /only allowed Status/,
        )
        assert.throws(
            () => parsePlanTasks(plan(section("A", "#1", "**Status:** canceled\n")), "epic"),
            /only allowed Status/,
        )
        // The plain `Name: value` form is rejected with the bold form as the hint.
        for (const old of [
            "### A\n\nKind: chore\nSummary: A.\n\nText.\n",
            "### A\n\n**Kind:** `chore`\nLabels: area=fe\n**Summary:** A.\n\nText.\n",
            "### [#1] A\n\n**Kind:** `chore`\nStatus: canceled\n**Summary:** A.\n",
            "### A\n\n**Kind:** `chore`\nSummary: A.\n\nText.\n",
        ])
            assert.throws(
                () => parsePlanTasks(plan(old), "epic"),
                /are written `\*\*(Kind|Labels|Status|Summary):\*\* <value>`/,
            )
        assert.throws(() => parsePlanTasks(plan(section("A"), section("A")), "epic"), /duplicate Task title/)
        assert.throws(
            () => parsePlanTasks(plan(section("A", "#1"), section("B", "#1")), "epic"),
            /duplicate Task marker #1/,
        )
        assert.throws(() => parsePlanTasks(plan(section("[x] A")), "epic"), /invalid Task marker/)
        assert.throws(() => parsePlanTasks(`# Epic\n\n${section("Stray")}`, "epic"), /outside `## Tasks`/)
        // A plan without `## Tasks` simply has no Tasks.
        assert.deepEqual(parsePlanTasks("# Epic\n\n## Ordered Tasks\n\n1. **A** — a.\n", "epic"), [])
        const canceled = parsePlanTasks(plan(section("A", "#1", "**Status:** `canceled`\n")), "epic")[0]
        assert.equal(canceled.issue === "tagged" && canceled.canceled, true)
    })

    it("parses a dependency graph and rejects unknown, repeated, self, canceled, cyclic, and misordered blockers", async () => {
        const by = (...titles: string[]) => `**Blocked by:** ${titles.map((title) => `\`${title}\``).join(", ")}\n`
        // A blocks B; B blocks C, D, and E; C, D, and E block F. Titles may hold spaces and commas.
        const diamond = parsePlanTasks(
            plan(
                section("A, first", "#1"),
                section("B", "#2", by("A, first")),
                section("C", undefined, `**Labels:** \`area=fe\`\n${by("B")}`),
                section("D", undefined, by("B")),
                section("E", undefined, by("B")),
                section("F", undefined, by("E", "C", "D")),
            ),
            "epic",
        )
        assert.deepEqual(
            diamond.map((task) => [task.title, task.blockedBy]),
            [
                ["A, first", []],
                ["B", ["A, first"]],
                ["C", ["B"]],
                ["D", ["B"]],
                ["E", ["B"]],
                ["F", ["E", "C", "D"]],
            ],
        )
        // The accepted list sorts blockers, so the line's order doesn't matter.
        assert.deepEqual(planTaskList(diamond)[5].blockedBy, ["C", "D", "E"])

        const rejects = (sections: string[], pattern: RegExp) =>
            assert.throws(() => parsePlanTasks(plan(...sections), "epic"), pattern)
        rejects([section("A"), section("B", undefined, by("Z"))], /names "Z", which isn't a Task/)
        rejects([section("A"), section("B", undefined, by("A", "A"))], /repeats "A"/)
        rejects([section("A", undefined, by("A"))], /can't block itself/)
        rejects([section("A"), section("B", undefined, "**Blocked by:** A\n")], /invalid `\*\*Blocked by:\*\*` entry/)
        rejects([section("A"), section("B", undefined, "**Blocked by:** `A`,\n")], /ends with a comma/)
        rejects(
            [section("A"), section("B", undefined, "Blocked by: `A`\n")],
            /are written `\*\*Blocked by:\*\* <value>`/,
        )
        rejects(
            [section("A", "#1", "**Status:** `canceled`\n"), section("B", undefined, by("A"))],
            /names "A", which is canceled/,
        )
        rejects(
            [section("A"), section("B", "#2", `${by("A")}**Status:** \`canceled\`\n`)],
            /canceled Task takes no part/,
        )
        rejects(
            [section("A", undefined, by("C")), section("B", undefined, by("A")), section("C", undefined, by("B"))],
            /cycle: "A" → "C" → "B" → "A"/,
        )
        rejects([section("B", undefined, by("A")), section("A")], /"B" comes before its blocker "A"/)
        // A field line after `**Summary:**` would otherwise become the start of the design, silently.
        for (const field of [
            "**Blocked by:** `A`",
            "**Labels:** `area=fe`",
            "**Status:** `canceled`",
            "**Kind:** `chore`",
        ])
            rejects(
                [section("A"), `### B\n\n**Kind:** \`feature\`\n**Summary:** B.\n${field}\n\nB outcome.\n`],
                /field line after `\*\*Summary:\*\*`.*Kind, Labels, Blocked by, Status, Summary/,
            )
        // Later in the design, a bold field name is ordinary text.
        assert.doesNotThrow(() =>
            parsePlanTasks(
                plan(section("A"), "### B\n\n**Kind:** `feature`\n**Summary:** B.\n\nIntro.\n\n**Status:** a note.\n"),
                "epic",
            ),
        )
    })

    it("names a blocker change in the Task list difference", async () => {
        const accepted = planTaskList(parsePlanTasks(plan(section("A"), section("B")), "epic"))
        const current = planTaskList(
            parsePlanTasks(plan(section("A"), section("B", undefined, "**Blocked by:** `A`\n")), "epic"),
        )
        assert.match(
            taskListDifference(accepted, current) ?? "",
            /Task 2: .* → "B" · feature · blocked by "A" · planned/,
        )
        assert.equal(taskListDifference(current, current), undefined)
    })
})

describe("Epic Task issue processing", () => {
    it("names the queued Tasks whose plan blockers are Done as startable, with their issue reads", async () => {
        const { root, directory, write } = await repo("github")
        try {
            // Parse is Done; Wire waits only on it; Ship waits on Wire too; Docs has started.
            await write(
                plan(
                    section("Parse", "#11"),
                    section("Wire", "#12", "**Blocked by:** `Parse`\n"),
                    section("Ship", "#13", "**Blocked by:** `Parse`, `Wire`\n"),
                    section("Docs", "#14"),
                    section("Drop", "#15", "**Status:** `canceled`\n"),
                ),
            )
            const result = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(
                        child("#11", "Parse", { status: "Done", closed: true }),
                        child("#12", "Wire"),
                        child("#13", "Ship", { status: "Backlog" }),
                        child("#14", "Docs", { status: "In Progress" }),
                        child("#15", "Drop", { status: "Canceled", closed: true }),
                    ),
                },
                tools,
            )
            // Backlog is repaired to Todo first; the rerun after the repair completes.
            const settled =
                result.state === "steps-needed"
                    ? await reconcilePlanTaskIssues(
                          root,
                          {
                              entityDir: directory,
                              parentPriority: "High",
                              children: github(
                                  child("#11", "Parse", { status: "Done", closed: true }),
                                  child("#12", "Wire"),
                                  child("#13", "Ship"),
                                  child("#14", "Docs", { status: "In Progress" }),
                                  child("#15", "Drop", { status: "Canceled", closed: true }),
                              ),
                          },
                          tools,
                      )
                    : result
            assert.ok(settled.state === "complete", JSON.stringify(settled))
            assert.deepEqual(settled.startable, [
                {
                    title: "Wire",
                    marker: "#12",
                    read: {
                        tool: "mcp__github__issue_read",
                        arguments: { method: "get", owner: "example", repo: "app", issue_number: 12 },
                    },
                },
            ])
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("creates untagged Tasks, tags them, and finishes on a rerun", async () => {
        const { root, directory, epicPath, write } = await repo("github")
        try {
            await write(plan(section("Parser"), section("CLI")))
            const first = await reconcilePlanTaskIssues(
                root,
                { entityDir: directory, parentPriority: "High", children: github() },
                tools,
            )
            assert.equal(first.state, "steps-needed")
            const steps = first.state === "steps-needed" ? first.steps : []
            assert.deepEqual(
                steps.map((step) => [step.title, step.effect]),
                [
                    ["Parser", "create"],
                    ["CLI", "create"],
                ],
            )
            const create = steps[0].effect === "create" ? steps[0].mutation : undefined
            assert.deepEqual(create?.arguments, {
                method: "create",
                ...repository,
                title: "Parser",
                body: "Parser outcome.",
                labels: ["Kind: Feature"],
                parent_issue_number: 10,
            })
            const evidence = {
                tool: create!.tool,
                arguments: create!.arguments,
                response: { id: "5", url: "https://github.com/example/app/issues/11" },
            }
            assert.deepEqual(
                await recordPlanTaskIssue(
                    root,
                    { entityDir: directory, title: "Parser", marker: "#11", evidence },
                    tools,
                ),
                {
                    state: "tagged",
                    title: "Parser",
                    marker: "#11",
                },
            )
            await assert.rejects(
                () => recordPlanTaskIssue(root, { entityDir: directory, title: "CLI", marker: "#12", evidence }, tools),
                /another Task title/,
            )
            await assert.rejects(
                () => recordPlanTaskIssue(root, { entityDir: directory, title: "CLI", marker: "#11" }, tools),
                /already contains Task marker #11/,
            )
            assert.equal(
                (await recordPlanTaskIssue(root, { entityDir: directory, title: "Parser", marker: "#11" }, tools))
                    .state,
                "unchanged",
            )
            // Tagging drops the design, now in the issue body, and keeps the fields and summary.
            assert.equal(fs.readFileSync(epicPath, "utf-8"), plan(section("Parser", "#11"), section("CLI")))
            // The parent records which issue the tagged Task is, for piton's core to find a worker's base: its planned
            // children in piton's daemon (`children_planned`).
            const taskIssues = async () => {
                const status = await readEntityStatus(path.join(root, directory))
                return status.entity === "epic" ? status.taskIssues : undefined
            }
            assert.deepEqual(await taskIssues(), [{ marker: "#11", item: { provider: "github", issueNumber: 11 } }])
            const planned = fakeDaemon.source(root).requests.filter((request) => request.type === "children_planned")
            assert.deepEqual(planned.at(-1), {
                type: "children_planned",
                parent: "github:example/app#10",
                children: [{ id: "github:example/app#11", reference: "#11", title: "Parser" }],
            })

            // The session stopped after #12 was created but before its tag; the rerun's
            // title lookup tags it instead of creating a duplicate.
            const retry = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser"), child("#12", "CLI")),
                },
                tools,
            )
            const item = { provider: "github" as const, issueNumber: 12 }
            assert.deepEqual(retry, {
                state: "steps-needed",
                steps: [{ title: "CLI", marker: "#12", effect: "tag", item }],
            })
            await recordPlanTaskIssue(root, { entityDir: directory, title: "CLI", marker: "#12", item }, tools)
            const done = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser"), child("#12", "CLI")),
                },
                tools,
            )
            assert.deepEqual(done, githubComplete(directory, todo(["#11", "Parser"], ["#12", "CLI"])))
            assert.deepEqual(await taskIssues(), [
                { marker: "#11", item: { provider: "github", issueNumber: 11 } },
                { marker: "#12", item: { provider: "github", issueNumber: 12 } },
            ])

            // A parent tagged before Task issues were recorded fills them in on its next complete reconcile.
            const status = await readEntityStatus(path.join(root, directory))
            if (status.entity !== "epic") throw new Error("expected an Epic")
            const { taskIssues: _, ...untracked } = status
            await writeEntityStatus(path.join(root, directory), untracked)
            await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser"), child("#12", "CLI")),
                },
                tools,
            )
            assert.equal((await taskIssues())?.length, 2)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("skips children already tagged in the plan and stops on ambiguous titles", async () => {
        const { root, directory, write } = await repo("github")
        try {
            // #11 was renamed in the plan but kept its original issue title.
            await write(plan(section("Parser core", "#11"), section("Parser")))
            const result = await reconcilePlanTaskIssues(
                root,
                { entityDir: directory, parentPriority: "High", children: github(child("#11", "Parser")) },
                tools,
            )
            assert.equal(result.state === "steps-needed" && result.steps[0].effect, "create")
            const ambiguous = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser"), child("#20", "Parser"), child("#21", "Parser")),
                },
                tools,
            )
            assert.equal(ambiguous.state, "blocked")
            assert.match(ambiguous.state === "blocked" ? ambiguous.reason : "", /#20, #21/)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("repairs partial board setup and checks the lifecycle of a title match", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Parser", "#11"), section("CLI")))
            const repair = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(
                        child("#11", "Parser", { onBoard: false, status: undefined, priority: undefined }),
                    ),
                },
                tools,
            )
            assert.equal(repair.state, "steps-needed")
            assert.deepEqual(repair.state === "steps-needed" ? repair.steps.map((step) => step.effect) : [], [
                "addToProject",
                "setStatus",
                "setPriority",
                "create",
            ])
            // Auto-added as Backlog with no Priority (Project automation): moved to Todo with the Epic's Priority.
            const automated = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser", { status: "Backlog", priority: undefined })),
                },
                tools,
            )
            const automatedSteps = automated.state === "steps-needed" ? automated.steps : []
            assert.deepEqual(
                automatedSteps.map((step) => step.effect),
                ["setStatus", "setPriority", "create"],
            )
            assert.deepEqual(
                automatedSteps[0].effect === "setStatus" && automatedSteps[0].mutation.arguments.updated_field,
                { name: "Status", value: "Todo" },
            )
            // A Priority already set on the Task is kept, and Todo needs no change.
            const kept = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser", { status: "Todo", priority: "Low" })),
                },
                tools,
            )
            assert.deepEqual(kept.state === "steps-needed" ? kept.steps.map((step) => step.effect) : [], ["create"])
            // A Task canceled on the tracker is never pulled back into Todo.
            const canceled = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser", { closed: true, status: "Canceled", priority: undefined })),
                },
                tools,
            )
            assert.deepEqual(canceled.state === "steps-needed" ? canceled.steps.map((step) => step.effect) : [], [
                "create",
            ])

            const started = await reconcilePlanTaskIssues(
                root,
                {
                    entityDir: directory,
                    parentPriority: "High",
                    children: github(child("#11", "Parser"), child("#13", "CLI", { status: "In Progress" })),
                },
                tools,
            )
            assert.equal(started.state, "blocked")
            assert.equal(started.state === "blocked" && started.task, "CLI")
            // A started title match is never tagged.
            assert.deepEqual(started.state === "blocked" ? started.steps : undefined, [])
            const missing = await reconcilePlanTaskIssues(
                root,
                { entityDir: directory, parentPriority: "High", children: github() },
                tools,
            )
            assert.match(missing.state === "blocked" ? missing.reason : "", /#11 is not a child issue/)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("cancels queued and started Tasks, never a Done one, and finishes an interrupted cancel", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Dropped", "#14", "**Status:** `canceled`\n")))
            const run = async (facts: Partial<GitHubPlanChild>) =>
                await reconcilePlanTaskIssues(
                    root,
                    { entityDir: directory, parentPriority: "High", children: github(child("#14", "Dropped", facts)) },
                    tools,
                )
            const queued = await run({ status: "Todo" })
            assert.deepEqual(queued.state === "steps-needed" ? queued.steps.map((step) => step.effect) : [], [
                "cancel",
                "close",
            ])
            const interrupted = await run({ status: "Canceled", closed: false })
            assert.deepEqual(interrupted.state === "steps-needed" ? interrupted.steps.map((step) => step.effect) : [], [
                "close",
            ])
            assert.deepEqual(await run({ status: "Canceled", closed: true }), githubComplete(directory))
            for (const status of ["In Progress", "In Review"]) {
                const started = await run({ status })
                assert.deepEqual(started.state === "steps-needed" ? started.steps.map((step) => step.effect) : [], [
                    "cancel",
                    "close",
                ])
            }
            const done = await run({ status: "Done", closed: true })
            assert.equal(done.state, "blocked")
            assert.match(done.state === "blocked" ? done.reason : "", /Done Task can't be canceled/)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("moves a Linear queued Task from Backlog to Todo and fills a missing Priority", async () => {
        const { root, directory, write } = await repo("linear")
        try {
            await write(plan(section("Parser", "ENG-4")))
            const run = async (facts: Partial<LinearPlanChild>) =>
                await reconcilePlanTaskIssues(
                    root,
                    {
                        entityDir: directory,
                        parentPriority: "High",
                        children: linear(linearChild("ENG-4", "Parser", facts)),
                    },
                    tools,
                )
            const backlog = await run({ status: "Backlog", priority: undefined })
            assert.deepEqual(
                backlog.state === "steps-needed" &&
                    backlog.steps[0].effect !== "tag" &&
                    backlog.steps[0].mutation.arguments,
                {
                    id: "ENG-4",
                    state: "Todo",
                    priority: 2,
                },
            )
            assert.deepEqual(
                await run({ status: "Todo", priority: "Low" }),
                linearComplete(directory, todo(["ENG-4", "Parser"])),
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("creates Task issues with the kind label and the Task's Labels selection on both trackers", async () => {
        const area = {
            appliesTo: ["deliverable"],
            cardinality: "oneOrMore",
            values: { fe: { name: "Area: FE", color: "#1D76DB", description: "" } },
        }
        for (const provider of ["github", "linear"] as const) {
            const groups = {
                kind: provider === "linear" ? linearKindGroup() : kindLabels().groups.kind,
                area: { ...area, ...(provider === "linear" ? { scope: "workspace" } : {}) },
            }
            const { root, directory, write } = await repo(provider, { groups })
            try {
                await write(plan(section("Parser", undefined, "**Labels:** `area=fe`\n")))
                const children = provider === "github" ? github() : linear()
                const result = await reconcilePlanTaskIssues(
                    root,
                    { entityDir: directory, parentPriority: "High", children },
                    tools,
                )
                const create =
                    result.state === "steps-needed" && result.steps[0].effect === "create" ? result.steps[0] : undefined
                assert.deepEqual(create?.mutation.arguments.labels, ["Area: FE", "Kind: Feature"], provider)

                await write(plan(section("Parser")))
                const blocked = await reconcilePlanTaskIssues(
                    root,
                    { entityDir: directory, parentPriority: "High", children },
                    tools,
                )
                assert.equal(blocked.state, "blocked", `${provider}: a required group needs a value`)
                assert.match(blocked.state === "blocked" ? blocked.reason : "", /label group "area" is oneOrMore/)
            } finally {
                fs.rmSync(root, { recursive: true, force: true })
            }
        }
    })

    it("creates Linear issues in the Epic's Project with Todo and Priority", async () => {
        const { root, directory, epicPath, write } = await repo("linear")
        try {
            await write(plan(section("Parser"), section("Dropped", "ENG-3", "**Status:** `canceled`\n")))
            const result = await reconcilePlanTaskIssues(
                root,
                { entityDir: directory, parentPriority: "High", children: linear(linearChild("ENG-3", "Dropped")) },
                tools,
            )
            assert.equal(result.state, "steps-needed")
            const steps = result.state === "steps-needed" ? result.steps : []
            assert.deepEqual(steps[0].effect === "create" && steps[0].mutation.arguments, {
                team: "Engineering",
                title: "Parser",
                description: "Parser outcome.",
                project: "project-uuid",
                state: "Todo",
                priority: 2,
            })
            assert.deepEqual(steps[1].effect === "cancel" && steps[1].mutation.arguments, {
                id: "ENG-3",
                state: "Canceled",
            })
            const create = steps[0].effect === "create" ? steps[0].mutation : undefined
            assert.equal(
                (
                    await recordPlanTaskIssue(
                        root,
                        {
                            entityDir: directory,
                            title: "Parser",
                            marker: "ENG-4",
                            evidence: {
                                tool: create!.tool,
                                arguments: create!.arguments,
                                response: { id: "ENG-4", uuid: "uuid-ENG-4" },
                            },
                        },
                        tools,
                    )
                ).state,
                "tagged",
            )
            assert.match(fs.readFileSync(epicPath, "utf-8"), /^### \[ENG-4\] Parser$/m)
            // A Linear Task is recorded by its issue UUID, which a worker's item ID carries.
            const recorded = await readEntityStatus(path.join(root, directory))
            assert.deepEqual(recorded.entity === "epic" && recorded.taskIssues, [
                { marker: "ENG-4", item: { provider: "linear", issueId: "uuid-ENG-4" } },
            ])
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("orders GitHub sub-issues to match the plan once every Task is settled", async () => {
        const { root, directory, write } = await repo("github")
        // Applies reorder steps to a sub-issue list as GitHub's reprioritize does.
        const apply = (issues: GitHubPlanChild[], steps: readonly PlanTaskIssueStep[]) => {
            const order = [...issues]
            for (const step of steps) {
                if (step.effect !== "reorder") throw new Error(`unexpected ${step.effect} step`)
                const args = step.mutation.arguments
                const moved = order.splice(
                    order.findIndex((issue) => issue.issueId === args.sub_issue_id),
                    1,
                )[0]
                const anchor = order.findIndex((issue) => issue.issueId === (args.before_id ?? args.after_id))
                order.splice(args.before_id === undefined ? anchor + 1 : anchor, 0, moved)
            }
            return order
        }
        try {
            // The issue's example: four existing issues linked first, then six created after them,
            // while the plan lists the six new Tasks first.
            const fresh = ["A", "B", "C", "D", "E", "F"].map((title, index) => child(`#${21 + index}`, title))
            const existing = ["W", "X", "Y", "Z"].map((title, index) => child(`#${11 + index}`, title))
            await write(plan(...[...fresh, ...existing].map((issue) => section(issue.title, issue.marker))))
            const run = async (issues: GitHubPlanChild[]) =>
                await reconcilePlanTaskIssues(
                    root,
                    { entityDir: directory, parentPriority: "High", children: github(...issues) },
                    tools,
                )
            const linked = [...existing, ...fresh]
            const result = await run(linked)
            assert.equal(result.state, "steps-needed")
            const steps = result.state === "steps-needed" ? result.steps : []
            assert.ok(steps.every((step) => step.effect === "reorder"))
            assert.deepEqual(steps[0].effect === "reorder" && steps[0].mutation, {
                tool: "mcp__github__sub_issue_write",
                arguments: {
                    method: "reprioritize",
                    ...repository,
                    issue_number: 10,
                    sub_issue_id: 1021,
                    before_id: 1011,
                },
            })
            const ordered = apply(linked, steps)
            assert.deepEqual(
                ordered.map((issue) => issue.title),
                ["A", "B", "C", "D", "E", "F", "W", "X", "Y", "Z"],
            )
            assert.deepEqual(
                await run(ordered),
                githubComplete(
                    directory,
                    todo(...[...fresh, ...existing].map((issue): [string, string] => [issue.marker, issue.title])),
                ),
            )

            // While a Task still needs its issue, ordering waits for the run that settles it.
            await write(
                plan(section("New"), ...[...fresh, ...existing].map((issue) => section(issue.title, issue.marker))),
            )
            const pending = await run(linked)
            assert.deepEqual(pending.state === "steps-needed" ? pending.steps.map((step) => step.effect) : [], [
                "create",
            ])
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("puts canceled Tasks and children outside the plan after the plan's Tasks, in their current order", async () => {
        assert.deepEqual(
            planChildOrder(
                parsePlanTasks(
                    plan(section("A", "#3"), section("Dropped", "#1", "**Status:** `canceled`\n"), section("B", "#2")),
                    "epic",
                ),
                ["#9", "#1", "#2", "#8", "#3"],
            ),
            ["#3", "#2", "#9", "#1", "#8"],
        )
        assert.deepEqual(childMoves(["#1", "#2", "#3"], ["#1", "#2", "#3"]), [])
        assert.deepEqual(childMoves(["#2", "#1", "#3"], ["#1", "#2", "#3"]), [{ marker: "#1", before: "#2" }])
        assert.deepEqual(childMoves(["#1", "#3", "#2"], ["#1", "#2", "#3"]), [{ marker: "#2", after: "#1" }])
    })

    it("returns no Linear reorder steps, and rejects children from the other tracker", async () => {
        const { root, directory, write } = await repo("linear")
        try {
            await write(plan(section("A", "ENG-2"), section("B", "ENG-1")))
            const run = async (children: ReturnType<typeof linear> | ReturnType<typeof github>) =>
                await reconcilePlanTaskIssues(root, { entityDir: directory, parentPriority: "High", children }, tools)
            assert.deepEqual(
                await run(linear(linearChild("ENG-1", "B"), linearChild("ENG-2", "A"))),
                linearComplete(directory, todo(["ENG-2", "A"], ["ENG-1", "B"])),
            )
            await assert.rejects(() => run(github()), /children are github issues, but the tracker is linear/)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("orders a Linear Epic's Project issues through sortOrder with the registered server's credential", async () => {
        const { root, directory, write } = await repo("linear")
        fs.writeFileSync(
            path.join(root, ".piton/mcp.json"),
            JSON.stringify({
                mcpServers: {
                    linear: { url: "https://mcp.linear.app/mcp", headers: { Authorization: "Bearer ${ORDER_KEY}" } },
                },
            }),
        )
        // A fake Linear GraphQL API over one Project's issues, paged two at a time.
        const issues = new Map<string, number>()
        const writes: Array<{ id: string; sortOrder: number }> = []
        const authorizations = new Set<string>()
        const options = {
            projectTrusted: true,
            env: { ORDER_KEY: "linear-key" } as NodeJS.ProcessEnv,
            fetch: (async (_url: string, init: RequestInit) => {
                authorizations.add((init.headers as Record<string, string>).Authorization)
                const { query, variables } = JSON.parse(String(init.body))
                if (query.includes("issueUpdate")) {
                    writes.push(variables)
                    issues.set(variables.id, variables.sortOrder)
                    return Response.json({ data: { issueUpdate: { success: true } } })
                }
                assert.equal(variables.id, "project-uuid")
                const all = [...issues.keys()]
                const start = variables.after ? Number(variables.after) : 0
                const nodes = all.slice(start, start + 2).map((id) => ({
                    id,
                    identifier: id.replace("uuid-", ""),
                    sortOrder: issues.get(id),
                    // A subtask Linear put in the Project with its parent Task; ordering leaves it to its parent.
                    parent: id === "uuid-ENG-7" ? { id: "uuid-ENG-1" } : null,
                }))
                const hasNextPage = start + 2 < all.length
                return Response.json({
                    data: {
                        parent: {
                            issues: {
                                nodes,
                                pageInfo: { hasNextPage, endCursor: hasNextPage ? String(start + 2) : null },
                            },
                        },
                    },
                })
            }) as unknown as typeof fetch,
        }
        const order = () => orderLinearPlanTaskIssues(root, { entityDir: directory }, tools, options)
        const sorted = () =>
            [...issues.entries()].sort((left, right) => left[1] - right[1]).map(([id]) => id.replace("uuid-", ""))
        try {
            // The plan's first Task sits last, and its second sits behind an issue outside the plan.
            await write(
                plan(
                    section("A", "ENG-3"),
                    section("B", "ENG-1"),
                    section("Dropped", "ENG-4", "**Status:** `canceled`\n"),
                ),
            )
            for (const [marker, position] of [
                ["ENG-7", 0.25],
                ["ENG-4", 1],
                ["ENG-9", 2],
                ["ENG-1", 3],
                ["ENG-3", 4],
            ] as const)
                issues.set(`uuid-${marker}`, position)
            assert.deepEqual(await order(), { state: "ordered", moved: ["ENG-3", "ENG-1"] })
            // ENG-3 moved to the front, below the first top-level position; ENG-1 between ENG-3 and ENG-4.
            assert.deepEqual(writes, [
                { id: "uuid-ENG-3", sortOrder: 0 },
                { id: "uuid-ENG-1", sortOrder: 0.5 },
            ])
            assert.deepEqual(sorted(), ["ENG-3", "ENG-7", "ENG-1", "ENG-4", "ENG-9"])
            assert.deepEqual([...authorizations], ["linear-key"])
            writes.length = 0
            assert.deepEqual(await order(), { state: "unchanged" })
            assert.deepEqual(writes, [])
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
        const other = await repo("github")
        try {
            await other.write(plan(section("A", "#1")))
            await assert.rejects(
                orderLinearPlanTaskIssues(other.root, { entityDir: other.directory }, tools, options),
                /orders only Linear parents/,
            )
        } finally {
            fs.rmSync(other.root, { recursive: true, force: true })
        }
    })

    it("orders a Linear parent Task's sub-issues through subIssueSortOrder", async () => {
        const { root } = await repo("linear")
        fs.writeFileSync(
            path.join(root, ".piton/mcp.json"),
            JSON.stringify({
                mcpServers: {
                    linear: { url: "https://mcp.linear.app/mcp", headers: { Authorization: "Bearer ${ORDER_KEY}" } },
                },
            }),
        )
        // A fake Linear GraphQL API over one issue's sub-issues.
        const positions = new Map<string, number>([
            ["uuid-ENG-22", 1],
            ["uuid-ENG-21", 2],
        ])
        const writes: Array<{ id: string; sortOrder: number }> = []
        const options = {
            projectTrusted: true,
            env: { ORDER_KEY: "linear-key" } as NodeJS.ProcessEnv,
            fetch: (async (_url: string, init: RequestInit) => {
                const { query, variables } = JSON.parse(String(init.body))
                if (query.includes("issueUpdate")) {
                    assert.match(query, /subIssueSortOrder: \$sortOrder/)
                    writes.push(variables)
                    positions.set(variables.id, variables.sortOrder)
                    return Response.json({ data: { issueUpdate: { success: true } } })
                }
                assert.match(query, /issue\(id: \$id\)[\s\S]*children\(/)
                assert.equal(variables.id, "eng-20-uuid")
                const nodes = [...positions].map(([id, subIssueSortOrder]) => ({
                    id,
                    identifier: id.replace("uuid-", ""),
                    subIssueSortOrder,
                    parent: { id: "eng-20-uuid" },
                }))
                return Response.json({
                    data: { parent: { children: { nodes, pageInfo: { hasNextPage: false, endCursor: null } } } },
                })
            }) as unknown as typeof fetch,
        }
        try {
            const parent = await parentTask(root, "linear")
            await parent.write(subtasks(section("Parse", "ENG-21"), section("Wire", "ENG-22")))
            const order = () => orderLinearPlanTaskIssues(root, { entityDir: parent.directory }, tools, options)
            assert.deepEqual(await order(), { state: "ordered", moved: ["ENG-21"] })
            assert.deepEqual(writes, [{ id: "uuid-ENG-21", sortOrder: 0 }])
            assert.deepEqual(await order(), { state: "unchanged" })
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("creates a parent Task's subtasks as its own sub-issues on both trackers", async () => {
        for (const provider of ["github", "linear"] as const) {
            const { root } = await repo(provider)
            try {
                const parent = await parentTask(root, provider)
                await parent.write(subtasks(section("Parse"), section("Wire", undefined, "**Blocked by:** `Parse`\n")))
                const children =
                    provider === "github"
                        ? github()
                        : // The Epic-level Project issue and an unrelated sub-issue are outside this parent.
                          linear()
                const result = await reconcilePlanTaskIssues(
                    root,
                    { entityDir: parent.directory, parentPriority: "High", children },
                    tools,
                )
                assert.equal(result.state, "steps-needed", provider)
                const create =
                    result.state === "steps-needed" && result.steps[0].effect === "create" ? result.steps[0] : undefined
                const args = create!.mutation.arguments
                if (provider === "github") assert.equal(args.parent_issue_number, 20)
                else {
                    assert.equal(args.parentId, "ENG-20")
                    assert.equal("project" in args, false)
                }
                const response =
                    provider === "github" ? { url: "https://github.com/example/app/issues/21" } : { id: "ENG-21" }
                const marker = provider === "github" ? "#21" : "ENG-21"
                await recordPlanTaskIssue(
                    root,
                    {
                        entityDir: parent.directory,
                        title: "Parse",
                        marker,
                        evidence: { tool: create!.mutation.tool, arguments: args, response },
                    },
                    tools,
                )
                assert.match(fs.readFileSync(parent.planPath, "utf-8"), new RegExp(`^### \\[${marker}\\] Parse$`, "m"))
                // Evidence of a create under another parent is refused.
                const elsewhere =
                    provider === "github" ? { ...args, parent_issue_number: 10 } : { ...args, parentId: "ENG-99" }
                await assert.rejects(
                    () =>
                        recordPlanTaskIssue(
                            root,
                            {
                                entityDir: parent.directory,
                                title: "Wire",
                                marker: provider === "github" ? "#22" : "ENG-22",
                                evidence: {
                                    tool: create!.mutation.tool,
                                    arguments: { ...elsewhere, title: "Wire" },
                                    response,
                                },
                            },
                            tools,
                        ),
                    /under this parent/,
                )
            } finally {
                fs.rmSync(root, { recursive: true, force: true })
            }
        }
    })

    it("keeps a Linear Epic's own Tasks apart from the subtasks Linear puts in its Project", async () => {
        const { root, directory, write } = await repo("linear")
        try {
            await write(plan(section("Parser", "ENG-3")))
            // ENG-9 is a subtask of ENG-3 that Linear placed in the Project: it isn't one of the Epic's Tasks.
            const children = linear(linearChild("ENG-3", "Parser"), linearChild("ENG-9", "Parser", { parent: "ENG-3" }))
            assert.deepEqual(
                await reconcilePlanTaskIssues(root, { entityDir: directory, parentPriority: "High", children }, tools),
                linearComplete(directory, todo(["ENG-3", "Parser"])),
            )
            // The Epic records its own Task by the UUID from the read, not the subtask.
            const epic = await readEntityStatus(path.join(root, directory))
            assert.deepEqual(epic.entity === "epic" && epic.taskIssues, [
                { marker: "ENG-3", item: { provider: "linear", issueId: "uuid-ENG-3" } },
            ])
            // A parent Task's children must all be its own sub-issues.
            const parent = await parentTask(root, "linear")
            await parent.write(subtasks(section("Parse", "ENG-21")))
            await assert.rejects(
                () =>
                    reconcilePlanTaskIssues(
                        root,
                        {
                            entityDir: parent.directory,
                            parentPriority: "High",
                            children: linear(linearChild("ENG-21", "Parse", { parent: "ENG-3" })),
                        },
                        tools,
                    ),
                /isn't a sub-issue of ENG-20/,
            )
            assert.deepEqual(
                await reconcilePlanTaskIssues(
                    root,
                    {
                        entityDir: parent.directory,
                        parentPriority: "High",
                        children: linear(linearChild("ENG-21", "Parse", { parent: "ENG-20" })),
                    },
                    tools,
                ),
                linearComplete(parent.directory, todo(["ENG-21", "Parse"])),
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("accepts only a reviewed Task list, and processes issues only for the accepted one", async () => {
        const { root, directory, epicPath } = await repo("github")
        const epicDir = path.join(root, directory)
        const reviewed = plan(section("Parser"), section("CLI"))
        // A saved plan round as review_epic leaves it, with the text it reviewed.
        const planRound = (
            round: number,
            signoff: "approved" | "blocked",
            candidate: string,
            pass: Record<string, unknown> = { kind: "review" },
        ) => {
            const roundDir = path.join(epicDir, "reviews", `plan-${round.toString().padStart(3, "0")}`)
            fs.mkdirSync(roundDir, { recursive: true })
            fs.writeFileSync(path.join(roundDir, "pass.json"), JSON.stringify(pass))
            fs.writeFileSync(path.join(roundDir, "outcome.json"), JSON.stringify({ exitCode: 0, signoff }))
            fs.writeFileSync(path.join(roundDir, "candidate.md"), candidate)
        }
        const processIssues = async () =>
            await reconcilePlanTaskIssues(
                root,
                { entityDir: directory, parentPriority: "High", children: github() },
                tools,
            )
        try {
            fs.writeFileSync(epicPath, reviewed)
            const accept = () => acceptPlanTasks(epicDir, { root, projectConfig: loadProjectConfig(root) })
            await assert.rejects(accept(), /no plan review has run/)
            // An Epic never accepted can't create issues.
            await assert.rejects(processIssues, /isn't accepted yet/)
            planRound(1, "blocked", reviewed)
            await assert.rejects(accept(), /plan-001 blocked/)
            // A reviewed copy the parser refuses, with the plan fixed since: the error names the stale review.
            const misordered = reviewed.replace(/(\*\*Summary:\*\* [^\n]*\n)/, "$1**Blocked by:** `Parser`\n")
            planRound(2, "approved", misordered, { kind: "verification", of: 1 })
            await assert.rejects(accept(), /changed after plan-002[\s\S]*doesn't parse/)
            planRound(2, "approved", reviewed, { kind: "verification", of: 1 })
            // A Task added after the review isn't accepted.
            fs.writeFileSync(epicPath, plan(section("Parser"), section("CLI"), section("Docs")))
            await assert.rejects(accept(), /changed after plan-002[\s\S]*Task 3: added "Docs"/)
            // Rewording a design or summary keeps the reviewed list.
            fs.writeFileSync(
                epicPath,
                reviewed.replace("CLI outcome.", "CLI outcome, reworded.").replace("CLI summary.", "CLI, reworded."),
            )
            assert.equal((await accept()).state, "accepted")
            assert.equal((await processIssues()).state, "steps-needed")

            // After acceptance, a reorder or a Kind change refuses until it is reviewed and accepted.
            fs.writeFileSync(epicPath, plan(section("CLI"), section("Parser")))
            await assert.rejects(processIssues, /differs from the accepted one[\s\S]*Task 1: "Parser"/)
            fs.writeFileSync(
                epicPath,
                reviewed.replace("### CLI\n\n**Kind:** `feature`", "### CLI\n\n**Kind:** `chore`"),
            )
            await assert.rejects(processIssues, /Task 2: "CLI" · feature · planned → "CLI" · chore · planned/)
            // Tagging a Task with its issue marker and editing design text need no acceptance.
            fs.writeFileSync(epicPath, plan(section("Parser", "#11"), `${section("CLI")}\nMore detail.\n`))
            assert.equal(
                (
                    await reconcilePlanTaskIssues(
                        root,
                        { entityDir: directory, parentPriority: "High", children: github(child("#11", "Parser")) },
                        tools,
                    )
                ).state,
                "steps-needed",
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})

const token = "0f6c1b8e-6a51-4d2c-9f3e-2b7a4c5d6e7f"
const accepted = (branch: string) =>
    [
        "# Rollout",
        "",
        "## Overview",
        "",
        "Why it matters.",
        "",
        "### Plan highlights",
        "",
        "- Ship it.",
        "",
        "## Task delivery strategy",
        "",
        "Integrate on one branch.",
        "",
        "## Tasks",
        "",
        "**Branch relation:** `umbrella`",
        `**Umbrella branch:** \`${branch}\``,
        "",
        "### [#11] Parser",
        "",
        "**Kind:** `feature`",
        "**Summary:** Parse the input.",
        "",
        "### CLI",
        "",
        "**Kind:** `chore`",
        "**Blocked by:** `Parser`",
        "**Summary:** Wire it.",
        "",
        "1. nested",
        "   - list",
        "",
        "```md",
        "## not a section",
        "```",
        "",
    ].join("\n")

describe("Branch relations and restore", () => {
    it("parses the branch relation lines and rejects invalid ones", async () => {
        assert.deepEqual(parsePlanBranching(accepted("10-rollout"), "epic"), {
            relation: "umbrella",
            umbrella: "10-rollout",
        })
        // No line, or no Task list section, is the `none` relation.
        assert.deepEqual(parsePlanBranching("# E\n\n## Tasks\n", "epic"), { relation: "none" })
        assert.deepEqual(parsePlanBranching("# E\n", "epic"), { relation: "none" })
        const subtasksPlan = "# P\n\n## Subtasks\n\n**Branch relation:** `none`\n"
        assert.deepEqual(parsePlanBranching(subtasksPlan, "task"), { relation: "none" })
        // A line under a Task, or in another section, isn't a branch line.
        const below = accepted("x").replace(
            "**Summary:** Parse the input.",
            "**Summary:** Parse.\n\n**Branch relation:** `none`",
        )
        assert.equal(parsePlanBranching(below, "epic").relation, "umbrella")
        assert.throws(
            () => parsePlanBranching(accepted("x").replace("`umbrella`", "`stack`"), "epic"),
            /needs ``\*\*Branch relation:\*\* `none` `` or/,
        )
        assert.throws(
            () => parsePlanBranching(accepted("x").replace("`umbrella`", "umbrella"), "epic"),
            /needs ``\*\*Branch relation:\*\* `none` `` or/,
        )
        assert.throws(
            () =>
                parsePlanBranching(
                    accepted("x").replace("**Branch relation:** `umbrella`", "Branch relation: umbrella"),
                    "epic",
                ),
            /are written `\*\*Branch relation:\*\* <value>`/,
        )
        assert.throws(
            () =>
                parsePlanBranching(
                    accepted("x").replace(
                        "**Umbrella branch:** `x`",
                        "**Umbrella branch:** `x`\n**Umbrella branch:** `y`",
                    ),
                    "epic",
                ),
            /repeats `\*\*Umbrella branch:\*\*`/,
        )
        // The branch lines aren't Task fields: the Task list still parses.
        assert.deepEqual(
            parsePlanTasks(accepted("x"), "epic").map((task) => task.title),
            ["Parser", "CLI"],
        )
    })

    it("writes the umbrella branch line under the relation once", async () => {
        const directory = fs.mkdtempSync(path.join(os.tmpdir(), "umbrella-line-"))
        try {
            const file = path.join(directory, "epic.md")
            const withoutName = accepted("x").replace("**Umbrella branch:** `x`\n", "")
            fs.writeFileSync(file, withoutName)
            assert.equal(writeUmbrellaBranch(file, "epic", "10-rollout"), "written")
            assert.equal(fs.readFileSync(file, "utf-8"), accepted("10-rollout"))
            assert.equal(writeUmbrellaBranch(file, "epic", "10-rollout"), "unchanged")
            assert.throws(
                () => writeUmbrellaBranch(file, "epic", "other"),
                /already names the umbrella branch 10-rollout/,
            )
            fs.writeFileSync(file, withoutName.replace("`umbrella`", "`none`"))
            assert.throws(
                () => writeUmbrellaBranch(file, "epic", "x"),
                /no ``\*\*Branch relation:\*\* `umbrella` `` line/,
            )
        } finally {
            fs.rmSync(directory, { recursive: true, force: true })
        }
    })

    it("round-trips accepted epic.md through GitHub and Linear plan rendering", async () => {
        const source = accepted("10-rollout")
        for (const kind of ["github-plan-comment", "linear-plan-document"] as const) {
            const footer =
                kind === "github-plan-comment" ? "<sub>Sent via Pi. Model: a/b.</sub>" : "*Sent via Pi. Model: a/b.*"
            // Restore drops the publication marker and attribution; Linear documents need neither.
            const marked = `${renderProviderBody(source, { kind, parts: [] })}\n\n<!-- plan-publication:tok -->\n\n${footer}`
            assert.equal(restoreProviderSource(marked, kind, "Rollout"), source)
            assert.equal(
                restoreProviderSource(renderProviderBody(source, { kind, parts: [] }), kind, "Rollout"),
                source,
            )
        }
        // Linear never returns a `+++` fold.
        assert.throws(
            () =>
                restoreProviderSource(
                    renderProviderBody(source, { kind: "linear-plan-document", parts: [] }).replaceAll(">>>", "+++"),
                    "linear-plan-document",
                    "R",
                ),
            /no Full plan fold/,
        )
    })

    it("restores a GitHub Epic in a clone without its local files", async () => {
        const { root, directory, branch } = await repo("github")
        try {
            const source = accepted(branch)
            const body = `${renderProviderBody(source, { kind: "github-plan-comment", parts: [] })}\n\n<!-- plan-publication:${token} -->`
            const comment = (id: number, text: string) => ({
                id,
                body: text,
                html_url: `https://github.com/example/app/issues/10#issuecomment-${id}`,
            })
            const page = (comments: unknown[]) => ({
                tool: "mcp__github__issue_read",
                arguments: { method: "get_comments", ...repository, issue_number: 10, page: 1, perPage: 100 },
                response: comments,
            })
            const epic = {
                tool: "mcp__github__issue_read",
                arguments: { method: "get", ...repository, issue_number: 10 },
                // A real issue read: no numeric `id`.
                response: {
                    number: 10,
                    title: "Rollout",
                    body: "Roll out\n\n<sub>Sent via Pi. Model: x/y.</sub>",
                    html_url: "https://github.com/example/app/issues/10",
                    created_at: "2026-10-01T09:00:00Z",
                },
            }
            const pages = [page([comment(7, "discussion"), comment(8, body)])]

            // An existing local Epic for the same issue blocks restore under any slug.
            await assert.rejects(() => restoreEpic(root, { slug: "other", epic, pages }, tools), /already exists/)
            const local = path.join(root, directory)
            assert.deepEqual((await restoreEpicPlanSource(root, { entityDir: directory, pages }, tools)).source, source)

            // Another clone: no local files, and its daemon has no record of the Epic.
            fs.rmSync(local, { recursive: true })
            fakeDaemon.forget(root)
            await assert.rejects(
                () =>
                    restoreEpic(
                        root,
                        { slug: "rollout", epic, pages: [page([comment(8, body), comment(9, body)])] },
                        tools,
                    ),
                /found 2 published plans/,
            )
            await assert.rejects(
                () => restoreEpic(root, { slug: "rollout", epic, pages: [page([])] }, tools),
                /found 0/,
            )
            const noTasks = `${renderProviderBody(source.split("\n## Tasks")[0], { kind: "github-plan-comment", parts: [] })}\n\n<!-- plan-publication:${token} -->`
            await assert.rejects(
                () => restoreEpic(root, { slug: "rollout", epic, pages: [page([comment(8, noTasks)])] }, tools),
                /no `## Tasks` section/,
            )
            assert.equal(fs.existsSync(local), false)

            // A leftover directory without metadata is never overwritten or removed.
            fs.mkdirSync(local, { recursive: true })
            fs.writeFileSync(path.join(local, "notes.md"), "keep")
            await assert.rejects(() => restoreEpic(root, { slug: "rollout", epic, pages }, tools), /already exists/)
            assert.equal(fs.readFileSync(path.join(local, "notes.md"), "utf-8"), "keep")
            fs.rmSync(local, { recursive: true })

            // The slug only names the directory; the umbrella branch comes from the published plan, unfetched.
            const restored = await restoreEpic(root, { slug: "renamed", epic, pages }, tools)
            assert.equal(restored.directory, ".piton/.local/epics/10-renamed")
            const status = await readEntityStatus(path.join(root, restored.directory))
            assert.ok(status.entity === "epic")
            assert.deepEqual(status.umbrella, { name: branch })
            assert.equal(status.base, "main")
            assert.equal("phase" in status, false)
            assert.deepEqual(status.tracker.provider === "github" && status.tracker.planComment, {
                state: "published",
                token,
                id: 8,
                url: "https://github.com/example/app/issues/10#issuecomment-8",
            })
            assert.equal(fs.readFileSync(path.join(root, restored.directory, "epic.md"), "utf-8"), source)
            // The issue body's publication signature stays out of the brief.
            assert.equal(
                fs.readFileSync(path.join(root, restored.directory, "brief.md"), "utf-8"),
                "# Brief\n\nRoll out\n",
            )
            // The published plan's relation and Task list were accepted before it was published.
            assert.deepEqual(status.entity === "epic" && status.accepted, {
                relation: "umbrella",
                tasks: [
                    { title: "Parser", kind: "feature", labels: {}, blockedBy: [], status: "planned" },
                    { title: "CLI", kind: "chore", labels: {}, blockedBy: ["Parser"], status: "planned" },
                ],
            })

            // A restored clone has no Task directories; started Tasks come from the tracker.
            const children = github(
                child("#11", "Parser", { status: "In Progress" }),
                child("#12", "CLI", { status: "Done" }),
            )
            // Tagging drops CLI's design, as record_plan_task_issue does.
            const tagged = `${source.slice(0, source.indexOf("### CLI"))}### [#12] CLI\n\n**Kind:** \`chore\`\n**Blocked by:** \`Parser\`\n**Summary:** Wire it.\n`
            fs.writeFileSync(path.join(root, restored.directory, "epic.md"), tagged)
            assert.deepEqual(
                await reconcilePlanTaskIssues(
                    root,
                    { entityDir: restored.directory, parentPriority: "High", children },
                    tools,
                ),
                // Parser is still In Progress, so the parent can't ship yet; CLI is Done.
                githubComplete(restored.directory, [{ title: "Parser", marker: "#11", lifecycle: "inProgress" }]),
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})

describe("Linear Epic restore", () => {
    it("restores a Linear Epic from its Project read and attached plan document", async () => {
        const { root, directory, branch } = await repo("linear")
        try {
            const source = accepted(branch).replace("[#11]", "[ENG-11]")
            const body = `${renderProviderBody(source, { kind: "linear-plan-document", parts: [] })}\n\n*Sent via Pi. Model: a/b.*`
            const project = {
                tool: "mcp__linear__get_project",
                arguments: { query: "project-uuid" },
                response: {
                    id: "P-ENG-1",
                    uuid: "project-uuid",
                    name: "Rollout",
                    description: "Roll out",
                    url: "https://linear.app/example/project/rollout",
                    createdAt: "2026-10-01T09:00:00.000Z",
                },
            }
            const document = (id: string, content: string, title = "Plan") => ({
                id,
                title,
                url: `https://linear.app/example/document/${id === "document-uuid" ? "plan-slug" : id}`,
                content,
                archivedAt: null,
                issue: null,
                project: { id: "P-ENG-1" },
            })
            // Plan documents are fully read; documents with other titles aren't candidates.
            const plans = (...documents: ReturnType<typeof document>[]) => [
                project,
                {
                    tool: "mcp__linear__list_documents",
                    arguments: {
                        limit: 50,
                        includeArchived: true,
                        orderBy: "createdAt",
                        fields: ["id", "title", "url", "issue", "project"],
                        projectId: "project-uuid",
                    },
                    response: {
                        documents: [document("notes", "Notes", "Notes"), ...documents].map((item) => ({
                            ...item,
                            content: undefined,
                        })),
                        hasNextPage: false,
                    },
                },
                ...documents.map((item) => ({
                    tool: "mcp__linear__get_document",
                    arguments: { id: item.id },
                    response: item,
                })),
            ]
            const pages = plans(document("document-uuid", body))
            fs.rmSync(path.join(root, directory), { recursive: true })
            fakeDaemon.forget(root)
            await assert.rejects(
                () =>
                    restoreEpic(
                        root,
                        {
                            slug: "rollout",
                            epic: project,
                            pages: plans(document("document-uuid", body), document("second", body)),
                        },
                        tools,
                    ),
                /found 2 published plans/,
            )
            // A Plan document without a Full plan fold isn't a published plan.
            await assert.rejects(
                () =>
                    restoreEpic(
                        root,
                        { slug: "rollout", epic: project, pages: plans(document("draft", "Draft only.")) },
                        tools,
                    ),
                /found 0 published plans/,
            )
            const restored = await restoreEpic(root, { slug: "rollout", epic: project, pages }, tools)
            assert.equal(restored.directory, ".piton/.local/epics/20261001-rollout")
            const status = await readEntityStatus(path.join(root, restored.directory))
            assert.ok(status.entity === "epic")
            assert.deepEqual(status.umbrella, { name: branch })
            assert.deepEqual(status.tracker.provider === "linear" && status.tracker.planDocument, {
                state: "published",
                id: "document-uuid",
                url: "https://linear.app/example/document/plan-slug",
            })
            assert.equal(fs.readFileSync(path.join(root, restored.directory, "epic.md"), "utf-8"), source)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})

describe("Task design", () => {
    it("detects a changed issue body against the design a started Task last synced from", async () => {
        for (const provider of ["github", "linear"] as const) {
            const { root, directory, branch, write } = await repo(provider)
            try {
                const marker = provider === "github" ? "#11" : "ENG-11"
                await write(`# Epic\n\n## Tasks\n\n${section("Parser", marker)}`)
                const task = await initializeEntity(
                    {
                        entity: "task",
                        title: "Parser",
                        slug: "parser",
                        request: "Parse the input.",
                        kind: "feature",
                        reads:
                            provider === "github"
                                ? githubReads({ number: 11, parent: 10, repository })
                                : linearReads({ identifier: "ENG-11", uuid: "issue-uuid", projectId: "project-uuid" }),
                    },
                    { cwd: root, tools },
                )
                const read = (body: string) =>
                    provider === "github"
                        ? {
                              tool: "mcp__github__issue_read",
                              arguments: { method: "get", ...repository, issue_number: 11 },
                              response: { number: 11, body },
                          }
                        : {
                              tool: "mcp__linear__get_issue",
                              arguments: { id: "issue-uuid" },
                              response: { uuid: "issue-uuid", id: "ENG-11", description: body },
                          }
                const check = async (body: string) =>
                    await inspectTaskDesign(root, { entityDir: task.directory, evidence: read(body) }, tools)
                const footer =
                    provider === "github" ? "<sub>Sent via Pi. Model: a/b.</sub>" : "*Sent via Pi. Model: a/b.*"
                const original = `Parse the input.\n\n- Keep errors.\n\n${footer}`

                // A Task started before designs were tracked records the current one first.
                assert.deepEqual(await check(original), { state: "unrecorded" })
                const record = async (body: string) =>
                    (await recordTaskDesign(root, { entityDir: task.directory, evidence: read(body) }, tools)).state
                assert.equal(await record(original), "recorded")
                assert.equal(await record(original), "unchanged")

                // The signature, line endings, and trailing whitespace aren't design changes.
                assert.deepEqual(
                    await check("Parse the input.  \r\n\r\n- Keep errors.\r\n"),
                    { state: "unchanged" },
                    provider,
                )
                const redesigned = `Parse the input as a stream.\n\n- Keep errors.\n\n${footer}`
                assert.deepEqual(
                    await check(redesigned),
                    { state: "changed", design: "Parse the input as a stream.\n\n- Keep errors." },
                    provider,
                )
                assert.equal(await record(redesigned), "recorded")
                assert.deepEqual(await check(redesigned), { state: "unchanged" })

                // Only a read of this Task's own issue counts.
                const other =
                    provider === "github"
                        ? { ...read(original), arguments: { method: "get", ...repository, issue_number: 12 } }
                        : { ...read(original), arguments: { id: "other-uuid" } }
                await assert.rejects(
                    () => inspectTaskDesign(root, { entityDir: task.directory, evidence: other }, tools),
                    /argument (issue_number|id) must be/,
                )
                await assert.rejects(
                    () => inspectTaskDesign(root, { entityDir: directory, evidence: read(original) }, tools),
                    /needs a Task/,
                )
            } finally {
                fs.rmSync(root, { recursive: true, force: true })
            }
        }
    })
})

// A fake tracker relation store behind each provider's GraphQL API: `edges` holds [blocked, blocker] markers.
function relationApi(provider: "github" | "linear", edges: Array<[string, string]>) {
    const writes: string[] = []
    const authorizations = new Set<string>()
    const github = (query: string, variables: Record<string, unknown>) => {
        const marker = (value: unknown) => `#${String(value).replace("I_", "")}`
        const node = (number: string) => ({
            id: `I_${number.slice(1)}`,
            number: Number(number.slice(1)),
            title: number,
            url: `https://github.com/example/app/issues/${number.slice(1)}`,
            state: "OPEN",
            stateReason: null,
            repository: { nameWithOwner: number === "#99" ? "other/repo" : "example/app" },
            projectItems: { nodes: [] },
        })
        if (query.includes("addBlockedBy") || query.includes("removeBlockedBy")) {
            const edge: [string, string] = [marker(variables.issueId), marker(variables.blockingIssueId)]
            const add = query.includes("addBlockedBy")
            writes.push(`${add ? "add" : "remove"} ${edge[1]}→${edge[0]}`)
            if (add) edges.push(edge)
            else
                edges.splice(
                    edges.findIndex(([a, b]) => a === edge[0] && b === edge[1]),
                    1,
                )
            return { [add ? "addBlockedBy" : "removeBlockedBy"]: { issue: { id: variables.issueId } } }
        }
        const number = `#${variables.number}`
        if (!query.includes("blockedBy(")) return { repository: { issue: { id: `I_${variables.number}` } } }
        const nodes = edges.filter(([blocked]) => blocked === number).map(([, blocker]) => node(blocker))
        return {
            repository: { issue: { blockedBy: { nodes, pageInfo: { hasNextPage: false, endCursor: null } } } },
        }
    }
    const linear = (query: string, variables: Record<string, unknown>) => {
        const issue = (identifier: string) => ({
            id: `uuid-${identifier}`,
            identifier,
            title: identifier,
            url: `https://linear.app/x/issue/${identifier}`,
            state: { name: "Todo", type: "unstarted" },
        })
        const relation = ([blocked, blocker]: [string, string]) => ({
            id: `${blocker}→${blocked}`,
            type: "blocks",
            issue: issue(blocker),
            relatedIssue: issue(blocked),
        })
        if (query.includes("issueRelationCreate")) {
            const input = variables.input as { issueId: string; relatedIssueId: string }
            writes.push(`add ${input.issueId}→${input.relatedIssueId}`)
            edges.push([input.relatedIssueId, input.issueId])
            return { issueRelationCreate: { success: true } }
        }
        if (query.includes("issueRelationDelete")) {
            writes.push(`remove ${variables.id}`)
            edges.splice(
                edges.findIndex((edge) => relation(edge).id === variables.id),
                1,
            )
            return { issueRelationDelete: { success: true } }
        }
        const inverse = query.includes("inverseRelations")
        const nodes = edges.filter(([blocked, blocker]) => (inverse ? blocked : blocker) === variables.id).map(relation)
        return {
            issue: {
                [inverse ? "inverseRelations" : "relations"]: {
                    nodes,
                    pageInfo: { hasNextPage: false, endCursor: null },
                },
            },
        }
    }
    return {
        writes,
        authorizations,
        options: {
            projectTrusted: true,
            env: { GH_KEY: "github-key", LINEAR_KEY: "linear-key" } as NodeJS.ProcessEnv,
            fetch: (async (_url: string, init: RequestInit) => {
                authorizations.add((init.headers as Record<string, string>).Authorization)
                const { query, variables } = JSON.parse(String(init.body))
                return Response.json({ data: (provider === "github" ? github : linear)(query, variables) })
            }) as unknown as typeof fetch,
        },
    }
}

describe("Epic Task blocker sync", () => {
    it("makes relations between an Epic's Tasks equal its graph on both trackers, leaving other relations", async () => {
        for (const provider of ["github", "linear"] as const) {
            const { root, directory, write } = await repo(provider)
            fs.writeFileSync(
                path.join(root, ".piton/mcp.json"),
                JSON.stringify({
                    mcpServers: {
                        github: {
                            url: "https://api.githubcopilot.com/mcp/",
                            headers: { Authorization: "Bearer ${GH_KEY}" },
                        },
                        linear: {
                            url: "https://mcp.linear.app/mcp",
                            headers: { Authorization: "Bearer ${LINEAR_KEY}" },
                        },
                    },
                }),
            )
            const m = (n: number) => (provider === "github" ? `#${n}` : `ENG-${n}`)
            const outside = provider === "github" ? "#99" : "ENG-99"
            try {
                await write(
                    plan(
                        section("A", m(1)),
                        section("B", m(2), "**Blocked by:** `A`\n"),
                        section("C", m(3), "**Blocked by:** `A`, `B`\n"),
                        section("Dropped", m(4), "**Status:** `canceled`\n"),
                    ),
                )
                // Stale: A blocked by B (reversed), C blocked by the canceled Task. Kept: B blocked by an outside
                // issue, and the canceled Task blocked by one.
                const edges: Array<[string, string]> = [
                    [m(1), m(2)],
                    [m(3), m(4)],
                    [m(2), outside],
                    [m(4), outside],
                ]
                const fake = relationApi(provider, edges)
                const sync = () => syncPlanTaskBlockers(root, { entityDir: directory }, tools, fake.options)
                const result = await sync()
                assert.deepEqual(result, {
                    state: "synced",
                    removed: [
                        { item: m(1), blocker: m(2) },
                        { item: m(3), blocker: m(4) },
                    ],
                    added: [
                        { item: m(2), blocker: m(1) },
                        { item: m(3), blocker: m(1) },
                        { item: m(3), blocker: m(2) },
                    ],
                })
                // Every removal runs before the first add, so a reversed pair never forms a cycle.
                const firstAdd = fake.writes.findIndex((entry) => entry.startsWith("add"))
                assert.ok(
                    fake.writes.slice(firstAdd).every((entry) => entry.startsWith("add")),
                    fake.writes.join("; "),
                )
                assert.deepEqual(
                    [...edges].sort(),
                    [
                        [m(2), outside],
                        [m(4), outside],
                        [m(2), m(1)],
                        [m(3), m(1)],
                        [m(3), m(2)],
                    ].sort(),
                )
                assert.deepEqual(await sync(), { state: "unchanged" })
                // GitHub takes a bearer token; Linear takes the API key as is.
                assert.deepEqual([...fake.authorizations], [provider === "github" ? "Bearer github-key" : "linear-key"])

                // A Task without its issue yet stops the sync before any provider call.
                await write(plan(section("A", m(1)), section("New", undefined, "**Blocked by:** `A`\n")))
                await assert.rejects(sync(), /"New" has no issue yet; run reconcile_plan_task_issues/)
            } finally {
                fs.rmSync(root, { recursive: true, force: true })
            }
        }
    })

    it("refuses while epic.md's graph differs from the accepted one", async () => {
        const { root, directory, epicPath, write } = await repo("github")
        try {
            await write(plan(section("A", "#1"), section("B", "#2")))
            fs.writeFileSync(epicPath, plan(section("A", "#1"), section("B", "#2", "**Blocked by:** `A`\n")))
            await assert.rejects(
                syncPlanTaskBlockers(root, { entityDir: directory }, tools, relationApi("github", []).options),
                /differs from the accepted one[\s\S]*blocked by "A"/,
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })
})

describe("process_plan_tasks", () => {
    const text = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] })
    /** One issue's item in the Project, as `list_project_items` holds it. */
    const projectItems = (number: number, fields: { status?: string; priority?: string } = {}) => {
        const field = (id: number, name: string, value: string | undefined) => ({
            id,
            name,
            data_type: "single_select",
            value: value === undefined ? null : { name: value },
        })
        return {
            tool: "mcp__github__projects_list",
            arguments: {
                method: "list_project_items",
                owner: "example",
                owner_type: "user",
                project_number: 3,
                query: `repo:example/app is:issue #${number}`,
                field_names: ["Status", "Priority", "Phase"],
            },
            response: text({
                items:
                    fields.status === undefined
                        ? []
                        : [
                              {
                                  id: 5000 + number,
                                  content: { id: 1000 + number, number, repository: "example/app" },
                                  fields: [
                                      field(1, "Status", fields.status),
                                      field(2, "Priority", fields.priority),
                                      field(3, "Phase", undefined),
                                  ],
                              },
                          ],
            }),
        }
    }
    const subIssuePage = (
        parent: number,
        page: number,
        issues: { number: number; title: string; state?: string }[],
    ) => ({
        tool: "mcp__github__issue_read",
        arguments: { method: "get_sub_issues", ...repository, issue_number: parent, perPage: 100, page },
        response: text(issues.map((issue) => ({ id: 1000 + issue.number, state: "open", ...issue }))),
    })

    it("asks for the parent's item and the sub-issues, then each sub-issue's item, then returns the creates with their records", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Parser", "#11"), section("CLI")))
            const run = async (reads?: unknown) =>
                await processPlanTasks(root, { entityDir: directory, ...(reads ? { reads } : {}) }, tools)
            const first = await run()
            assert.ok(first.state === "readRequired")
            // The child pages and the item reads take lists; the reply marks them.
            assert.deepEqual(
                first.reads.map((read) => [read.as, read.arguments.method, read.list ?? false]),
                [
                    ["parent", "list_project_items", false],
                    ["children", "get_sub_issues", true],
                ],
            )
            const parent = projectItems(10, { status: "In Progress", priority: "High" })
            const children = [subIssuePage(10, 1, [{ number: 11, title: "Parser" }])]
            const second = await run({ parent, children })
            assert.ok(second.state === "readRequired")
            assert.deepEqual(
                second.reads.map((read) => [read.as, read.arguments.query, read.list]),
                [["items", "repo:example/app is:issue #11", true]],
            )

            const ready = await run({
                parent,
                children,
                items: [projectItems(11, { status: "Todo", priority: "High" })],
            })
            assert.ok(ready.state === "ready", JSON.stringify(ready))
            // Parser is settled; CLI needs its issue, created under the parent with its record.
            assert.equal(ready.next.length, 1)
            assert.equal(ready.next[0].arguments.method, "create")
            assert.equal(ready.next[0].arguments.parent_issue_number, 10)
            assert.deepEqual(ready.next[0].record, {
                tool: "record_plan_task_issue",
                arguments: { entityDir: directory, title: "CLI" },
            })
            // The record takes the marker from the create response.
            await recordPlanTaskIssue(
                root,
                {
                    entityDir: directory,
                    title: "CLI",
                    evidence: {
                        tool: ready.next[0].tool,
                        arguments: ready.next[0].arguments,
                        response: { url: "https://github.com/example/app/issues/12" },
                    },
                },
                tools,
            )

            const done = await run({
                parent,
                children: [
                    subIssuePage(10, 1, [
                        { number: 11, title: "Parser" },
                        { number: 12, title: "CLI" },
                    ]),
                ],
                items: [
                    projectItems(11, { status: "Todo", priority: "High" }),
                    projectItems(12, { status: "Todo", priority: "High" }),
                ],
            })
            assert.ok(done.state === "ready" && done.facts, JSON.stringify(done))
            assert.deepEqual(done.next, [{ tool: "sync_plan_task_blockers", arguments: { entityDir: directory } }])
            assert.deepEqual(
                done.facts.startable.map((task) => task.marker),
                ["#11", "#12"],
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("repairs a sub-issue off the board, and stops on a blocked Task", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Parser", "#11")))
            const parent = projectItems(10, { status: "In Progress", priority: "High" })
            const children = [subIssuePage(10, 1, [{ number: 11, title: "Parser" }])]
            const repair = await processPlanTasks(
                root,
                { entityDir: directory, reads: { parent, children, items: [projectItems(11)] } },
                tools,
            )
            assert.ok(repair.state === "ready")
            assert.deepEqual(
                repair.next.map((step) => step.arguments.method),
                ["add_project_item", "update_project_item", "update_project_item"],
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("links a tagged issue that isn't a child yet, only after reading it", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Parser", "#11")))
            const parent = projectItems(10, { status: "In Progress", priority: "High" })
            const children = [subIssuePage(10, 1, [])]
            const run = async (links?: unknown[]) =>
                await processPlanTasks(
                    root,
                    { entityDir: directory, reads: { parent, children, items: [], ...(links ? { links } : {}) } },
                    tools,
                )
            // Nothing is written before the issue's read: it's asked for under `links`, a list.
            const asked = await run()
            assert.ok(asked.state === "readRequired", JSON.stringify(asked))
            assert.deepEqual(
                asked.reads.map((read) => [read.as, read.list, read.arguments.query]),
                [["links", true, "repo:example/app is:issue #11"]],
            )
            // Queued on the board: the sub-issue add, with the issue ID from its Project item.
            const linked = await run([projectItems(11, { status: "Todo" })])
            assert.ok(linked.state === "ready", JSON.stringify(linked))
            assert.deepEqual(linked.next[0].arguments, {
                method: "add",
                ...repository,
                issue_number: 10,
                sub_issue_id: 1011,
            })
            // Off the board: it goes on the board first, since only its Project item carries the issue ID.
            const offBoard = await run([projectItems(11)])
            assert.ok(offBoard.state === "ready")
            assert.equal(offBoard.next[0].arguments.method, "add_project_item")
            // Started elsewhere: never linked.
            const started = await run([projectItems(11, { status: "In Progress" })])
            assert.match(started.state === "stop" ? started.reason : "", /can't be linked as a queued Task/)
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("refuses later reads without the earlier rounds' reads", async () => {
        const { root, directory, write } = await repo("github")
        try {
            await write(plan(section("Parser", "#11")))
            await assert.rejects(
                () => processPlanTasks(root, { entityDir: directory, reads: { items: [projectItems(11)] } }, tools),
                /parent, children/,
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("reads a Linear parent Task's sub-issues and Priority, and builds their facts", async () => {
        const { root } = await repo("linear")
        try {
            const parent = await parentTask(root, "linear")
            await parent.write(subtasks(section("Parse", "ENG-21")))
            const run = async (reads?: unknown) =>
                await processPlanTasks(root, { entityDir: parent.directory, ...(reads ? { reads } : {}) }, tools)
            const asked = await run()
            assert.ok(asked.state === "readRequired")
            assert.deepEqual(
                asked.reads.map((read) => [read.as, read.tool, read.list ?? false]),
                [
                    ["parent", "mcp__linear__get_issue", false],
                    ["children", "mcp__linear__list_issues", true],
                ],
            )
            const listing = asked.reads[1]
            assert.equal(listing.arguments.parentId, "ENG-20")
            const result = await run({
                parent: {
                    tool: asked.reads[0].tool,
                    arguments: asked.reads[0].arguments,
                    response: text({ id: "ENG-20", priority: { value: 2, name: "High" } }),
                },
                children: [
                    {
                        tool: listing.tool,
                        arguments: listing.arguments,
                        response: text({
                            issues: [
                                {
                                    id: "ENG-21",
                                    uuid: "eng-21-uuid",
                                    title: "Parse",
                                    status: "Todo",
                                    priority: { value: 2, name: "High" },
                                    parentId: "ENG-20",
                                },
                            ],
                            hasNextPage: false,
                        }),
                    },
                ],
            })
            assert.ok(result.state === "ready", JSON.stringify(result))
            assert.deepEqual(
                result.next.map((step) => step.tool),
                ["order_linear_plan_task_issues", "sync_plan_task_blockers"],
            )
            assert.deepEqual(
                result.facts?.startable.map((task) => task.marker),
                ["ENG-21"],
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("reads a Linear Epic's Project issues, keeping only its own Tasks", async () => {
        const { root, directory, write } = await repo("linear")
        try {
            await write(plan(section("Parser", "ENG-11")))
            const asked = await processPlanTasks(root, { entityDir: directory }, tools)
            assert.ok(asked.state === "readRequired")
            assert.deepEqual(
                asked.reads.map((read) => [read.as, read.tool]),
                [
                    ["parent", "mcp__linear__get_project"],
                    ["children", "mcp__linear__list_issues"],
                ],
            )
            const listing = asked.reads[1]
            assert.equal(listing.arguments.project, "project-uuid")
            const issue = (id: string, extra: Record<string, unknown> = {}) => ({
                id,
                uuid: `${id.toLowerCase()}-uuid`,
                title: id === "ENG-11" ? "Parser" : "A subtask",
                status: "Todo",
                priority: { value: 2, name: "High" },
                ...extra,
            })
            const result = await processPlanTasks(
                root,
                {
                    entityDir: directory,
                    reads: {
                        parent: {
                            tool: asked.reads[0].tool,
                            arguments: asked.reads[0].arguments,
                            response: text({ uuid: "project-uuid", priority: { value: 2, name: "High" } }),
                        },
                        children: [
                            {
                                tool: listing.tool,
                                arguments: listing.arguments,
                                // A Task's subtask sits in the Project too, with its parent: it isn't the Epic's.
                                response: text({
                                    issues: [issue("ENG-11"), issue("ENG-12", { parentId: "ENG-11" })],
                                    hasNextPage: false,
                                }),
                            },
                        ],
                    },
                },
                tools,
            )
            assert.ok(result.state === "ready", JSON.stringify(result))
            assert.deepEqual(
                result.facts?.startable.map((task) => task.marker),
                ["ENG-11"],
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("links a tagged Linear issue only when it's queued and sits nowhere else", async () => {
        const { root, directory, write } = await repo("linear")
        try {
            await write(plan(section("Parser", "ENG-11")))
            const asked = await processPlanTasks(root, { entityDir: directory }, tools)
            assert.ok(asked.state === "readRequired")
            const [parentRead, listing] = asked.reads
            const reads = {
                parent: {
                    tool: parentRead.tool,
                    arguments: parentRead.arguments,
                    response: text({ uuid: "project-uuid", priority: { value: 2, name: "High" } }),
                },
                children: [
                    {
                        tool: listing.tool,
                        arguments: listing.arguments,
                        response: text({ issues: [], hasNextPage: false }),
                    },
                ],
            }
            const run = async (issue?: Record<string, unknown>) =>
                await processPlanTasks(
                    root,
                    {
                        entityDir: directory,
                        reads: {
                            ...reads,
                            ...(issue
                                ? {
                                      links: [
                                          {
                                              tool: "mcp__linear__get_issue",
                                              arguments: { id: "ENG-11" },
                                              response: text({ id: "ENG-11", uuid: "eng-11-uuid", ...issue }),
                                          },
                                      ],
                                  }
                                : {}),
                        },
                    },
                    tools,
                )
            const read = await run()
            assert.ok(read.state === "readRequired")
            assert.deepEqual(
                read.reads.map((entry) => [entry.as, entry.tool, entry.arguments.id]),
                [["links", "mcp__linear__get_issue", "ENG-11"]],
            )
            const linked = await run({ status: "Todo" })
            assert.ok(linked.state === "ready", JSON.stringify(linked))
            assert.deepEqual(linked.next[0].arguments, { id: "ENG-11", project: "project-uuid" })
            // A started issue, or one under another Project, is never moved.
            assert.equal((await run({ status: "In Progress" })).state, "stop")
            assert.equal((await run({ status: "Todo", projectId: "other-project" })).state, "stop")
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("links a tagged Linear issue under a parent Task only when it's in no Project and has no other parent", async () => {
        const { root } = await repo("linear")
        try {
            const parent = await parentTask(root, "linear")
            await parent.write(subtasks(section("Parse", "ENG-21")))
            const asked = await processPlanTasks(root, { entityDir: parent.directory }, tools)
            assert.ok(asked.state === "readRequired")
            const [parentRead, listing] = asked.reads
            const reads = {
                parent: {
                    tool: parentRead.tool,
                    arguments: parentRead.arguments,
                    response: text({ id: "ENG-20", priority: { value: 2, name: "High" } }),
                },
                children: [
                    {
                        tool: listing.tool,
                        arguments: listing.arguments,
                        response: text({ issues: [], hasNextPage: false }),
                    },
                ],
            }
            const run = async (issue: Record<string, unknown>) =>
                await processPlanTasks(
                    root,
                    {
                        entityDir: parent.directory,
                        reads: {
                            ...reads,
                            links: [
                                {
                                    tool: "mcp__linear__get_issue",
                                    arguments: { id: "ENG-21" },
                                    response: text({ id: "ENG-21", uuid: "eng-21-uuid", ...issue }),
                                },
                            ],
                        },
                    },
                    tools,
                )
            const linked = await run({ status: "Todo" })
            assert.ok(linked.state === "ready", JSON.stringify(linked))
            assert.deepEqual(linked.next[0].arguments, { id: "ENG-21", parentId: "ENG-20" })
            // In a Project it's already an Epic's Task; under another issue it's that issue's subtask.
            assert.equal((await run({ status: "Todo", projectId: "epic-project" })).state, "stop")
            assert.equal((await run({ status: "Todo", parentId: "ENG-99" })).state, "stop")
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
    })

    it("reads a GitHub parent Task's sub-issues, and stops on an issue-scoped Priority", async () => {
        const { root } = await repo("github")
        try {
            const parent = await parentTask(root, "github")
            await parent.write(subtasks(section("Parse", "#21")))
            const result = await processPlanTasks(
                root,
                {
                    entityDir: parent.directory,
                    reads: {
                        parent: projectItems(20, { status: "In Progress", priority: "High" }),
                        children: [subIssuePage(20, 1, [{ number: 21, title: "Parse" }])],
                        items: [projectItems(21, { status: "Todo", priority: "High" })],
                    },
                },
                tools,
            )
            assert.ok(result.state === "ready", JSON.stringify(result))
            assert.deepEqual(
                result.facts?.startable.map((task) => task.marker),
                ["#21"],
            )
        } finally {
            fs.rmSync(root, { recursive: true, force: true })
        }
        const issueScoped = await repo("github", undefined)
        try {
            writeProjectConfig(issueScoped.root, {
                branchFormat: "identifier-title",
                tracker: {
                    provider: "github",
                    mcpServer: "github",
                    repository,
                    project: { owner: "example", ownerType: "user", number: 3 },
                    labels: kindLabels(),
                    fields: {
                        status: { field: "Status", values: statuses },
                        priority: { scope: "issue", field: "Priority", values: ["High", "Low"] },
                    },
                },
                forge: { provider: "github", mcpServer: "github", repository },
            })
            await issueScoped.write(plan(section("Parser", "#11")))
            const stopped = await processPlanTasks(issueScoped.root, { entityDir: issueScoped.directory }, tools)
            assert.match(stopped.state === "stop" ? stopped.reason : "", /issue-scoped/)
        } finally {
            fs.rmSync(issueScoped.root, { recursive: true, force: true })
        }
    })
})
