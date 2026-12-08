import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import type { McpToolCatalog } from "../extensions/__lib/mcp.ts"
import { readEntity, readEntityStatus } from "../workflows/extensions/__lib/entity.ts"
import { fakeDaemon } from "./fake-daemon.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { initializeEntity } from "../workflows/extensions/init/entity.ts"
import { startTask, type StartTask, type StartTaskInput } from "../workflows/extensions/init/start.ts"
import { fixtureCatalog, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { kindLabelNames, kindLabels, linearKindGroup, linearPhases, phaseValues } from "./workflow-phase-fixtures.ts"
import { githubReads, linearReads } from "./workflow-issue-reads-fixture.ts"

const repository = { owner: "example", repo: "project" }
const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}
const text = (value: unknown) => ({ content: [{ type: "text", text: JSON.stringify(value) }] })
const area = {
    appliesTo: ["epic", "deliverable"] as ("epic" | "deliverable")[],
    cardinality: "zeroOrMore" as const,
    values: { cli: { name: "Area: CLI", color: "#000000", description: "" } },
}
// The plan gate: a Task carrying it waits for the user's approval of its plan.
const gate = {
    appliesTo: ["deliverable"] as ("epic" | "deliverable")[],
    cardinality: "zeroOrMore" as const,
    values: { plan: { name: "Gate: Plan", color: "#000000", description: "" } },
}

function git(cwd: string, args: string[]): string {
    return cp.execFileSync("git", args, { cwd, encoding: "utf-8" }).trim()
}

function repo(tracker: "github" | "linear" = "github", options: { phase?: boolean } = {}): string {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-start-"))
    git(directory, ["init", "-b", "main"])
    git(directory, ["config", "user.email", "test@example.com"])
    git(directory, ["config", "user.name", "Test"])
    fs.writeFileSync(path.join(directory, ".gitignore"), "/.piton/.local\n")
    git(directory, ["add", ".gitignore"])
    git(directory, ["commit", "-m", "initial"])
    fs.mkdirSync(path.join(directory, ".piton"), { recursive: true })
    const phase = options.phase ?? true
    writeProjectConfig(directory, {
        branchFormat: "identifier-title",
        tracker:
            tracker === "github"
                ? {
                      provider: "github",
                      mcpServer: "github",
                      repository,
                      project: { owner: "example", ownerType: "user", number: 3 },
                      labels: { groups: { ...kindLabels().groups, area, gate } },
                      fields: {
                          status: { field: "Status", values: statuses },
                          ...(phase ? { phase: { field: "Phase", values: { ...phaseValues } } } : {}),
                          priority: { scope: "project", field: "Priority", values: ["High", "Low"] },
                      },
                  }
                : {
                      provider: "linear",
                      mcpServer: "linear",
                      team: "Engineering",
                      labels: { groups: { kind: linearKindGroup() } },
                      ...(phase ? { phase: linearPhases() } : {}),
                      statuses: { issues: statuses, projects: statuses },
                  },
        forge: { provider: "github", mcpServer: "github", repository },
    })
    prepareArtifactPersistence(directory)
    return directory
}

const catalog = (meToo = true): McpToolCatalog =>
    new Map([
        ...workflowMcpCatalog("github", "linear"),
        ...(meToo ? fixtureCatalog({ serverName: "github", serverToolName: "get_me", inputSchema: {} }) : []),
    ])

/** A `list_project_items` read of one issue with Status, Priority, and Phase. */
function projectItem(number: number, fields: { status: string; priority?: string; phase?: string | null }) {
    const field = (id: number, name: string, value: string | null | undefined) => ({
        id,
        name,
        data_type: "single_select",
        value: value == null ? null : { name: value },
    })
    return {
        tool: "mcp__github__projects_list",
        arguments: {
            method: "list_project_items",
            owner: "example",
            owner_type: "user",
            project_number: 3,
            query: `repo:example/project is:issue #${number}`,
            field_names: ["Status", "Priority", "Phase"],
        },
        response: text({
            items: [
                {
                    id: 9000 + number,
                    content: { number, repository: "example/project", title: `Issue ${number}` },
                    fields: [
                        field(1, "Status", fields.status),
                        field(2, "Priority", fields.priority),
                        field(3, "Phase", fields.phase),
                    ],
                },
            ],
        }),
    }
}

const comments = (number: number, bodies: string[] = []) => [
    {
        tool: "mcp__github__issue_read",
        arguments: { method: "get_comments", ...repository, issue_number: number, page: 1, perPage: 100 },
        response: text(bodies.map((body, i) => ({ id: i + 1, body, user: { login: "maintainer" } }))),
    },
]
const me = { tool: "mcp__github__get_me", arguments: {}, response: text({ login: "alex" }) }

/** Every GitHub read a start of issue `number` takes. */
function githubStart(number: number, extra: { labels?: string[]; status?: string; phase?: string | null } = {}) {
    return {
        ...githubReads({ number, labels: extra.labels ?? [kindLabelNames.chore] }),
        projectItem: projectItem(number, { status: extra.status ?? "Todo", priority: "High", phase: extra.phase }),
        comments: comments(number, ["Please keep it small."]),
        me,
    }
}
const intake = { title: "Issue 4", request: "Issue 4\n\nRequest 4.", slug: "issue-4" }

async function start(cwd: string, input: StartTaskInput, tools: McpToolCatalog = catalog()): Promise<StartTask> {
    return startTask(cwd, input, tools)
}

describe("start_task", () => {
    it("asks for every independent read at once, under the key each goes in", async () => {
        const cwd = repo()
        const result = await start(cwd, { reads: { issue: githubReads({ number: 4 }).issue } })
        assert.equal(result.state, "readRequired")
        if (result.state !== "readRequired") return
        assert.deepEqual(
            result.reads.map((read) => read.as),
            ["hierarchy", "projectItem", "comments", "me"],
        )
        // Only the comments key takes a list (it collects every page); the reply says so.
        assert.deepEqual(
            result.reads.filter((read) => read.list).map((read) => read.as),
            ["comments"],
        )
        const item = result.reads.find((read) => read.as === "projectItem")!
        // Field names, not IDs, and every configured field (GitHub adoption needs field_names: #352).
        assert.deepEqual(item.arguments.field_names, ["Status", "Priority", "Phase"])
        assert.equal(item.arguments.query, "repo:example/project is:issue #4")
    })

    it("returns the facts first, then starts with the intake and returns the board calls in order", async () => {
        const cwd = repo()
        const reads = githubStart(4, { labels: [kindLabelNames.chore] })
        const first = await start(cwd, { reads })
        assert.equal(first.state, "intakeRequired")
        if (first.state !== "intakeRequired") return
        assert.equal(first.facts.kind, "chore")
        assert.equal(first.facts.priority, "High")
        assert.deepEqual(first.facts.comments, [{ author: "maintainer", body: "Please keep it small." }])
        assert.equal(fs.existsSync(path.join(cwd, ".piton/.local/tasks")), false, "nothing is created before intake")

        const result = await start(cwd, { reads, intake: { ...intake, labels: { area: ["cli"] } } })
        assert.equal(result.state, "started")
        if (result.state !== "started") return
        assert.equal(result.directory, ".piton/.local/tasks/4-issue-4")
        const status = await readEntityStatus(path.join(cwd, result.directory))
        assert.ok(status.entity === "task" && status.kind === "chore")
        assert.deepEqual(
            result.next.map((call) => [call.tool, call.arguments.method ?? ""]),
            [
                ["mcp__github__projects_write", "update_project_item"],
                ["mcp__github__projects_write", "update_project_item"],
                ["mcp__github__issue_write", "update"],
                ["read_blockers", ""],
            ],
        )
        assert.deepEqual(result.next[0].arguments.updated_field, { name: "Status", value: "In Progress" })
        assert.deepEqual(result.next[1].arguments.updated_field, { name: "Phase", value: "Planning" })
        // The derived Area label joins the Kind label; the login from get_me becomes the assignee.
        assert.deepEqual(result.next[2].arguments.labels, ["Area: CLI", kindLabelNames.chore])
        assert.deepEqual(result.next[2].arguments.assignees, ["alex"])
        assert.deepEqual(result.next[3].arguments, { item: { issue: "#4" } })
        // start_task created the branch: the reply names the switch to it, not a create.
        assert.ok(result.then.includes("git switch 4-issue-4"))
        // The same directory, branch, and Resource IDs as init_task.
        const ids = (await readEntity(path.join(cwd, result.directory))).resourceIds
        assert.ok(JSON.stringify(ids).includes('"itemId":9004'))
        // Starting it took its item up in this session, and kept its In Progress and Planning as intent.
        assert.deepEqual(fakeDaemon.source(cwd).sessionItems.at(-1), "github:example/project#4")
        const item = fakeDaemon.source(cwd).items.get("github:example/project#4")
        assert.deepEqual(item?.status?.value, { kind: "lifecycle", lifecycle: "in_progress" })
        assert.equal(item?.phase?.value, "planning")
        assert.equal("keptState" in result, false)
        // The project has a plan gate and the issue doesn't carry it: the plan doesn't wait.
        assert.deepEqual(result.facts.gate, { gate: "continue", reason: "unmarked", label: "Gate: Plan" })
    })

    it("reports a marked issue's plan gate, so it takes the Planned path and waits for approval", async () => {
        const cwd = repo()
        const reads = githubStart(4, { labels: [kindLabelNames.chore, "Gate: Plan"] })
        const result = await start(cwd, { reads, intake })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.deepEqual(result.facts.gate, { gate: "awaitApproval", label: "Gate: Plan" })
        // The reply itself says to take the Planned path, not only the facts.
        assert.ok(result.then.includes("Planned path"))
    })

    it("asks for a non-Epic parent's plan pages as a list", async () => {
        const cwd = repo()
        const result = await start(cwd, {
            reads: {
                ...githubReads({ number: 5, parent: 9, parentLabels: [], labels: [kindLabelNames.chore] }),
                projectItem: projectItem(5, { status: "Todo", priority: "High" }),
                comments: comments(5),
                me,
            },
        })
        assert.ok(result.state === "readRequired", JSON.stringify(result))
        assert.deepEqual(
            result.reads.map((read) => [read.as, read.list]),
            [["parentPlan", true]],
        )
    })

    it("refuses later reads without the earlier rounds' reads", async () => {
        const cwd = repo()
        const { hierarchy: _hierarchy, ...withoutHierarchy } = githubReads({ number: 5, parent: 9, parentLabels: [] })
        await assert.rejects(start(cwd, { reads: withoutHierarchy }), /hierarchy \(for parent\)/)
        const { parent: _parent, ...withoutParent } = githubReads({
            number: 5,
            parent: 9,
            parentLabels: [],
            parentPlan: "none",
        })
        await assert.rejects(start(cwd, { reads: withoutParent }), /parent \(for parentPlan\)/)
    })

    it("starts new GitHub work from its create: no board reads, then the add, Priority, Planning, and blockers", async () => {
        const cwd = repo()
        const issue = githubReads({ number: 4, labels: [kindLabelNames.chore] }).issue
        const created = {
            tool: "mcp__github__issue_write",
            arguments: { method: "create", ...repository, title: "Issue 4", body: "Request 4." },
            response: text({ id: "1004", url: "https://github.com/example/project/issues/4" }),
        }
        // A new issue isn't on the board and the create set its assignee: only the hierarchy and comments.
        const asked = await start(cwd, { reads: { issue, created } })
        assert.ok(asked.state === "readRequired", JSON.stringify(asked))
        assert.deepEqual(
            asked.reads.map((read) => read.as),
            ["hierarchy", "comments"],
        )
        const reads = { issue, created, hierarchy: githubReads({ number: 4 }).hierarchy, comments: comments(4) }
        const result = await start(cwd, { reads, intake: { ...intake, priority: "High" } })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.facts.origin, "new")
        assert.deepEqual(
            result.next.map((call) => [
                call.arguments.method ?? call.tool,
                (call.arguments.updated_field as { name?: string } | undefined)?.name ?? "",
            ]),
            [
                ["add_project_item", ""],
                ["update_project_item", "Priority"],
                ["update_project_item", "Status"],
                ["update_project_item", "Phase"],
                ["read_blockers", ""],
            ],
        )
        // A create for another issue isn't this issue's.
        const other = { ...created, response: text({ url: "https://github.com/example/project/issues/9" }) }
        await assert.rejects(start(cwd, { reads: { issue, created: other } }), /different issue/)
    })

    it("routes by the Project's Status, not the issue's own", async () => {
        const cwd = repo()
        const result = await start(cwd, { reads: githubStart(4, { status: "In Progress" }) })
        // Started in another clone: restore it, never start it twice.
        assert.deepEqual(result.state === "handoff" && result.route, "restoreTask")
    })

    it("stops on finished work, a missing Project item, and an unconfigured Priority", async () => {
        const cwd = repo()
        const done = await start(cwd, { reads: githubStart(4, { status: "Done" }) })
        assert.equal(done.state, "stop")
        const reads = githubStart(4)
        const none = await start(cwd, {
            reads: { ...reads, projectItem: { ...reads.projectItem, response: text({ items: [] }) } },
        })
        assert.match(none.state === "stop" ? none.reason : "", /no item in the configured Project/)
        const odd = projectItem(4, { status: "Todo", priority: "Someday" })
        const priority = await start(cwd, { reads: { ...reads, projectItem: odd } })
        assert.match(priority.state === "stop" ? priority.reason : "", /Someday/)
    })

    it("asks for the Kind when the issue's labels don't settle it", async () => {
        const cwd = repo()
        const none = await start(cwd, { reads: githubStart(4, { labels: [] }), intake })
        assert.match(none.state === "intakeRequired" ? (none.ask ?? "") : "", /no Kind label/)
        const both = await start(cwd, {
            reads: githubStart(4, { labels: [kindLabelNames.chore, kindLabelNames.bugfix] }),
            intake,
        })
        assert.match(both.state === "intakeRequired" ? (both.ask ?? "") : "", /several Kind labels/)
        const chosen = await start(cwd, {
            reads: githubStart(4, { labels: [] }),
            intake: { ...intake, kind: "refactor" },
        })
        assert.equal(chosen.state, "started")
    })

    it("starts without an assignee when get_me isn't available, and says why", async () => {
        const cwd = repo()
        const { me: _me, ...reads } = githubStart(4)
        const first = await start(cwd, { reads: { issue: reads.issue } }, catalog(false))
        assert.ok(first.state === "readRequired" && !first.reads.some((read) => read.as === "me"))
        const result = await start(cwd, { reads, intake }, catalog(false))
        assert.ok(result.state === "started")
        if (result.state !== "started") return
        assert.ok(!result.next.some((call) => "assignees" in call.arguments))
        assert.match(result.skipped?.join(" ") ?? "", /context/)
    })

    it("fails with one actionable error when the tracker's MCP server isn't connected", async () => {
        const cwd = repo()
        await assert.rejects(
            start(cwd, { reads: githubStart(4) }, workflowMcpCatalog("linear")),
            /"github" MCP server, which isn't connected; run \/mcp reconnect github/,
        )
    })

    it("replaces a stale Phase and leaves Phase out when it isn't configured", async () => {
        const stale = await start(repo(), { reads: githubStart(4, { phase: "Self-Review" }), intake })
        assert.ok(stale.state === "started")
        if (stale.state !== "started") return
        assert.ok(stale.next.some((call) => (call.arguments.updated_field as { name?: string })?.name === "Phase"))

        const cwd = repo("github", { phase: false })
        const reads = githubStart(4)
        const item = {
            ...reads.projectItem,
            arguments: { ...reads.projectItem.arguments, field_names: ["Status", "Priority"] },
        }
        const plain = await start(cwd, { reads: { ...reads, projectItem: item }, intake })
        assert.ok(plain.state === "started")
        if (plain.state !== "started") return
        assert.ok(!plain.next.some((call) => (call.arguments.updated_field as { name?: string })?.name === "Phase"))
        // Without Phase, only In Progress is kept: no Phase that the tracker doesn't have.
        const kept = fakeDaemon.source(cwd).items.get("github:example/project#4")
        assert.deepEqual(kept?.status?.value, { kind: "lifecycle", lifecycle: "in_progress" })
        assert.equal(kept?.phase, undefined)
    })

    it("asks for the next comment page until the discussion is complete", async () => {
        const cwd = repo()
        const full = Array.from({ length: 100 }, (_, i) => ({ id: i + 1, body: `c${i}` }))
        const first = {
            tool: "mcp__github__issue_read",
            arguments: { method: "get_comments", ...repository, issue_number: 4, page: 1, perPage: 100 },
            response: text(full),
        }
        const result = await start(cwd, { reads: { ...githubStart(4), comments: [first] } })
        assert.ok(result.state === "readRequired")
        if (result.state !== "readRequired") return
        assert.deepEqual(
            result.reads.map((read) => [read.as, read.arguments.page]),
            [["comments", 2]],
        )
    })

    it("starts an Epic's planned Task from its plan Kind and records its design", async () => {
        const cwd = repo()
        const epic = await initializeEntity(
            {
                entity: "epic",
                title: "Epic",
                slug: "epic",
                request: "Epic.",
                object: { issueNumber: 1, issueUrl: "https://github.com/example/project/issues/1" },
            },
            { cwd, tools: catalog() },
        )
        const plan =
            "# Epic\n\n## Overview\n\nPlan.\n\n## Tasks\n\n### [#4] Issue 4\n\n**Kind:** `feature`\n**Summary:** Issue 4.\n"
        fs.writeFileSync(path.join(cwd, epic.directory, "epic.md"), plan)
        const { acceptTaskList } = await import("./workflow-phase-fixtures.ts")
        await acceptTaskList(path.join(cwd, epic.directory), plan)
        const reads = {
            ...githubReads({ number: 4, parent: 1, labels: [] }),
            projectItem: projectItem(4, { status: "Todo", priority: "High" }),
            comments: comments(4),
            me,
        }
        const result = await start(cwd, { reads, intake })
        assert.ok(result.state === "started", JSON.stringify(result))
        if (result.state !== "started") return
        assert.equal(result.facts.route, "planTask")
        assert.equal(result.directory, path.join(epic.directory, "tasks/4-issue-4"))
        const status = await readEntityStatus(path.join(cwd, result.directory))
        assert.ok(status.entity === "task" && status.kind === "feature" && status.design)
    })

    it("syncs an umbrella parent's branch from origin and starts the planned Task from it", async () => {
        const cwd = repo()
        const origin = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-start-origin-"))
        try {
            git(origin, ["init", "--bare", "-q", "-b", "main"])
            git(cwd, ["remote", "add", "origin", origin])
            git(cwd, ["push", "-q", "origin", "main"])
            const epic = await initializeEntity(
                {
                    entity: "epic",
                    title: "Rollout",
                    slug: "rollout",
                    request: "Rollout.",
                    object: { issueNumber: 1, issueUrl: "https://github.com/example/project/issues/1" },
                },
                { cwd, tools: catalog() },
            )
            const epicDir = path.join(cwd, epic.directory)
            const { acceptTaskList, umbrellaEpic } = await import("./workflow-phase-fixtures.ts")
            const lines = await umbrellaEpic(cwd, epicDir, "1-rollout")
            const plan = `# Epic\n\n## Overview\n\nPlan.\n\n## Tasks\n\n${lines}\n### [#4] Issue 4\n\n**Kind:** \`feature\`\n**Summary:** Issue 4.\n`
            fs.writeFileSync(path.join(epicDir, "epic.md"), plan)
            await acceptTaskList(epicDir, plan)
            // The umbrella branch moved on origin since this clone last saw it.
            git(cwd, ["switch", "-q", "1-rollout"])
            fs.writeFileSync(path.join(cwd, "shared.txt"), "from another clone\n")
            git(cwd, ["add", "shared.txt"])
            git(cwd, ["commit", "-q", "-m", "shared"])
            git(cwd, ["push", "-q", "origin", "1-rollout"])
            const pushed = git(cwd, ["rev-parse", "1-rollout"])
            git(cwd, ["reset", "-q", "--hard", "HEAD~1"])
            git(cwd, ["switch", "-q", "main"])

            const reads = {
                ...githubReads({ number: 4, parent: 1, labels: [] }),
                projectItem: projectItem(4, { status: "Todo", priority: "High" }),
                comments: comments(4),
                me,
            }
            const result = await start(cwd, { reads, intake })
            assert.ok(result.state === "started", JSON.stringify(result))
            if (result.state !== "started") return
            assert.equal(git(cwd, ["rev-parse", "1-rollout"]), pushed, "the umbrella branch is fast-forwarded")
            assert.deepEqual([result.branch.start, result.branch.target], ["1-rollout", "1-rollout"])
            assert.equal(git(cwd, ["rev-parse", result.branch.name]), pushed, "the Task starts from the synced branch")

            // A local commit origin doesn't have: nothing moves, and the start stops.
            git(cwd, ["switch", "-q", "1-rollout"])
            fs.writeFileSync(path.join(cwd, "local.txt"), "local\n")
            git(cwd, ["add", "local.txt"])
            git(cwd, ["commit", "-q", "-m", "local"])
            git(cwd, ["switch", "-q", "main"])
            fs.writeFileSync(
                path.join(epicDir, "epic.md"),
                `${plan}\n### [#5] Issue 5\n\n**Kind:** \`feature\`\n**Summary:** Issue 5.\n`,
            )
            await acceptTaskList(epicDir, `${plan}\n### [#5] Issue 5\n\n**Kind:** \`feature\`\n**Summary:** Issue 5.\n`)
            const second = await start(cwd, {
                reads: {
                    ...githubReads({ number: 5, parent: 1, labels: [] }),
                    projectItem: projectItem(5, { status: "Todo", priority: "High" }),
                    comments: comments(5),
                    me,
                },
                intake: { ...intake, title: "Issue 5", slug: "issue-5" },
            })
            assert.match(second.state === "stop" ? second.reason : JSON.stringify(second), /1-rollout.*ahead/)
        } finally {
            fs.rmSync(origin, { recursive: true, force: true })
        }
    })

    it("takes a Linear sub-issue's parent read without a hierarchy read", async () => {
        const cwd = repo("linear")
        const issue = linearReads({ identifier: "ENG-5", parentId: "ENG-9" }).issue
        const parent = { ...linearReads({ identifier: "ENG-9" }).issue, arguments: { id: "ENG-9" } }
        // Linear's parentId replaces GitHub's hierarchy read, so the read-round check doesn't ask for one.
        const result = await start(cwd, { reads: { issue, parent }, status: "Todo" })
        // It routes past the parent read: on to the parent's plan pages, never back to a hierarchy read.
        assert.ok(result.state === "readRequired", JSON.stringify(result))
        assert.ok(
            result.reads.every((read) => read.as !== "hierarchy"),
            JSON.stringify(result.reads.map((read) => read.as)),
        )
    })

    it("stops a Linear issue from another team", async () => {
        const cwd = repo("linear")
        const read = linearReads({ identifier: "OPS-4" }).issue
        const payload = JSON.parse((read.response.content[0] as { text: string }).text)
        const issue = { ...read, response: text({ ...payload, team: { name: "Operations" } }) }
        const result = await start(cwd, { reads: { issue } })
        assert.match(result.state === "stop" ? result.reason : "", /configured team Engineering/)
    })

    it("asks before starting a planned Task under a Kind its plan doesn't give", async () => {
        const cwd = repo()
        const epic = await initializeEntity(
            {
                entity: "epic",
                title: "Epic",
                slug: "epic",
                request: "Epic.",
                object: { issueNumber: 1, issueUrl: "https://github.com/example/project/issues/1" },
            },
            { cwd, tools: catalog() },
        )
        const plan =
            "# Epic\n\n## Overview\n\nPlan.\n\n## Tasks\n\n### [#4] Issue 4\n\n**Kind:** `feature`\n**Summary:** Issue 4.\n"
        fs.writeFileSync(path.join(cwd, epic.directory, "epic.md"), plan)
        const { acceptTaskList } = await import("./workflow-phase-fixtures.ts")
        await acceptTaskList(path.join(cwd, epic.directory), plan)
        const reads = {
            ...githubReads({ number: 4, parent: 1, labels: [] }),
            projectItem: projectItem(4, { status: "Todo", priority: "High" }),
            comments: comments(4),
            me,
        }
        const result = await start(cwd, { reads, intake: { ...intake, kind: "bugfix" } })
        assert.match(
            result.state === "intakeRequired" ? (result.ask ?? "") : "",
            /plan gives this Task the Kind feature/,
        )
    })

    it("starts a Linear issue with one save: In Progress, the assignee, and its labels with Planning", async () => {
        const cwd = repo("linear")
        const issue = linearReads({ identifier: "ENG-4", labels: ["Chore"] }).issue
        const listing = {
            tool: "mcp__linear__list_comments",
            arguments: { issueId: "eng-4-uuid", limit: 250 },
            response: text({ comments: [], hasNextPage: false }),
        }
        const asked = await start(cwd, { reads: { issue } })
        assert.ok(asked.state === "readRequired")
        if (asked.state !== "readRequired") return
        assert.deepEqual(
            asked.reads.map((read) => read.as),
            ["comments"],
        )
        assert.equal(asked.also?.length, 2, "status and the label facts")

        const catalogLabels = [
            { id: "phase", name: "Phase", isGroup: true, groupType: "singleSelect" as const },
            { id: "planning", name: "Planning", isGroup: false, parentId: "phase" },
            { id: "execution", name: "Execution", isGroup: false, parentId: "phase" },
            { id: "self", name: "Self-Review", isGroup: false, parentId: "phase" },
            { id: "chore", name: "Kind: Chore", isGroup: false },
        ]
        const result = await start(cwd, {
            reads: { issue, comments: [listing] },
            labels: { catalog: catalogLabels, applied: [] },
            status: "Todo",
            intake: { ...intake, kind: "chore", title: "Issue ENG-4", slug: "issue-eng-4" },
        })
        assert.ok(result.state === "started", JSON.stringify(result))
        if (result.state !== "started") return
        assert.equal(result.next.length, 2)
        assert.equal(result.next[0].tool, "mcp__linear__save_issue")
        assert.deepEqual(result.next[0].arguments, {
            id: "eng-4-uuid",
            state: "In Progress",
            assignee: "me",
            labels: ["planning", "chore"],
        })
        assert.deepEqual(result.next[1], { tool: "read_blockers", arguments: { item: { issue: "ENG-4" } } })
        // This Linear project has no plan gate: no gate is reported.
        assert.equal(result.facts.gate, undefined)

        // New work: the create set In Progress, Planning, labels, and the assignee, so only the blocker check is left,
        // and the In Progress the create set doesn't hand it off as started work.
        const fresh = linearReads({ identifier: "ENG-5", labels: ["Chore"] }).issue
        const created = {
            tool: "mcp__linear__save_issue",
            arguments: { team: "Engineering", title: "Issue ENG-5", state: "In Progress" },
            response: text({ id: "ENG-5", uuid: "eng-5-uuid" }),
        }
        const newWork = await start(cwd, {
            reads: {
                issue: fresh,
                created,
                comments: [{ ...listing, arguments: { issueId: "eng-5-uuid", limit: 250 } }],
            },
            labels: { catalog: catalogLabels, applied: ["planning", "chore"] },
            status: "In Progress",
            intake: { ...intake, kind: "chore", title: "Issue ENG-5", slug: "issue-eng-5" },
        })
        assert.ok(newWork.state === "started", JSON.stringify(newWork))
        assert.equal(newWork.facts.origin, "new")
        assert.deepEqual(newWork.next, [{ tool: "read_blockers", arguments: { item: { issue: "ENG-5" } } }])
    })

    it("hands off a resumed Task and the tracker being off", async () => {
        const cwd = repo()
        const reads = githubStart(4)
        const started = await start(cwd, { reads, intake })
        assert.equal(started.state, "started")
        const again = await start(cwd, { reads })
        assert.deepEqual(again.state === "handoff" && again.route, "resume")
        writeProjectConfig(cwd, {
            tracker: { provider: "none" },
            forge: { provider: "github", mcpServer: "github", repository },
        })
        const off = await start(cwd, { reads: { issue: reads.issue } })
        assert.deepEqual(off.state === "handoff" && off.route, "trackerOff")
    })
})
