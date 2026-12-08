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
import { entityRelations } from "../workflows/extensions/__lib/entity-record.ts"
import { prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import { startEpic, type StartEpic, type StartEpicInput } from "../workflows/extensions/init/start-epic.ts"
import { fixtureCatalog, workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { kindLabelNames, kindLabels, linearKindGroup, linearPhases, phaseValues } from "./workflow-phase-fixtures.ts"
import { githubIssueRead } from "./workflow-issue-reads-fixture.ts"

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

function repo(tracker: "github" | "linear" = "github"): string {
    const directory = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "workflow-start-epic-")))
    const git = (...args: string[]) => cp.execFileSync("git", args, { cwd: directory, encoding: "utf-8" })
    git("init", "-q", "-b", "main")
    git("config", "user.email", "test@example.com")
    git("config", "user.name", "Test")
    fs.writeFileSync(path.join(directory, ".gitignore"), "/.piton/.local\n")
    git("add", ".gitignore")
    git("commit", "-qm", "initial")
    fs.mkdirSync(path.join(directory, ".piton"), { recursive: true })
    writeProjectConfig(directory, {
        branchFormat: "identifier-title",
        tracker:
            tracker === "github"
                ? {
                      provider: "github",
                      mcpServer: "github",
                      repository,
                      project: { owner: "example", ownerType: "user", number: 3 },
                      labels: kindLabels(),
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
                      labels: { groups: { kind: linearKindGroup() } },
                      phase: linearPhases(),
                      statuses: { issues: statuses, projects: statuses },
                  },
        forge: { provider: "github", mcpServer: "github", repository },
    })
    prepareArtifactPersistence(directory)
    return directory
}

const catalog = (): McpToolCatalog =>
    new Map([
        ...workflowMcpCatalog("github", "linear"),
        ...fixtureCatalog({ serverName: "github", serverToolName: "get_me", inputSchema: {} }),
    ])
const start = (cwd: string, input: StartEpicInput): Promise<StartEpic> => startEpic(cwd, input, catalog())

const issueRead = (number: number, labels: string[] = []) => ({
    tool: "mcp__github__issue_read",
    arguments: { method: "get", ...repository, issue_number: number },
    response: text({
        number,
        title: `Rollout ${number}`,
        body: `Request ${number}.`,
        html_url: `https://github.com/example/project/issues/${number}`,
        labels: labels.map((name) => ({ name })),
    }),
})
function projectItem(number: number, status: string, priority?: string) {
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
            query: `repo:example/project is:issue #${number}`,
            field_names: ["Status", "Priority", "Phase"],
        },
        response: text({
            items: [
                {
                    id: 7000 + number,
                    content: { number, repository: "example/project" },
                    fields: [field(1, "Status", status), field(2, "Priority", priority), field(3, "Phase", undefined)],
                },
            ],
        }),
    }
}
const comments = (number: number) => [
    {
        tool: "mcp__github__issue_read",
        arguments: { method: "get_comments", ...repository, issue_number: number, page: 1, perPage: 100 },
        response: text([{ id: 1, body: "Ship it in two steps.", user: { login: "maintainer" } }]),
    },
]
const me = { tool: "mcp__github__get_me", arguments: {}, response: text({ login: "alex" }) }
const adopted = (number: number, status = "Todo", priority: string | undefined = "High") => ({
    item: issueRead(number),
    projectItem: projectItem(number, status, priority),
    comments: comments(number),
    me,
})
const intake = { title: "Rollout", request: "Rollout\n\nRequest.", slug: "rollout" }

describe("start_epic", () => {
    it("asks for the Project item, the discussion, and get_me together", async () => {
        const result = await start(repo(), { reads: { item: issueRead(12) } })
        assert.ok(result.state === "readRequired")
        // Only the comments key takes a list; the reply marks it.
        assert.deepEqual(
            result.reads.map((read) => [read.as, read.list ?? false]),
            [
                ["projectItem", false],
                ["comments", true],
                ["me", false],
            ],
        )
    })

    it("adopts a queued issue: facts first, then the Epic and its board calls in order", async () => {
        const cwd = repo()
        const reads = adopted(12)
        const first = await start(cwd, { reads })
        assert.ok(first.state === "intakeRequired")
        assert.equal(first.facts.origin, "adopted")
        assert.equal(first.facts.priority, "High")
        assert.deepEqual(first.facts.comments, [{ author: "maintainer", body: "Ship it in two steps." }])
        assert.equal(fs.existsSync(path.join(cwd, ".piton/.local/epics")), false, "nothing is created before intake")

        const result = await start(cwd, { reads, intake })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.directory, ".piton/.local/epics/12-rollout")
        assert.equal((await readEntityStatus(path.join(cwd, result.directory))).entity, "epic")
        assert.deepEqual(
            result.next.map((call) => [
                call.tool,
                (call.arguments.updated_field as { name?: string })?.name ?? call.arguments.method ?? "",
            ]),
            [
                ["mcp__github__projects_write", "Status"],
                ["mcp__github__projects_write", "Phase"],
                ["mcp__github__issue_write", "update"],
                ["read_blockers", ""],
            ],
        )
        assert.deepEqual(result.next[2].arguments.assignees, ["alex"])
        assert.deepEqual(result.next[2].arguments.labels, [kindLabelNames.epic])
        // Its In Progress and Planning are kept as intent at once.
        const view = await entityRelations(path.join(cwd, result.directory)).byDirectory(
            path.join(cwd, result.directory),
        )
        assert.ok(view.owner.kind === "tracked")
        assert.deepEqual(view.owner.item.status?.value, { kind: "lifecycle", lifecycle: "in_progress" })
        assert.equal(view.owner.item.phase?.value, "planning")
        const ids = JSON.stringify((await readEntity(path.join(cwd, result.directory))).resourceIds)
        assert.match(ids, /"itemId":\s*7012/, "the Project item ID is recorded")
    })

    it("refuses work that isn't queued, off-board, an unconfigured Priority, and Task work", async () => {
        const cwd = repo()
        const started = await start(cwd, { reads: adopted(12, "In Progress") })
        assert.match(started.state === "stop" ? started.reason : "", /not queued/)
        const reads = adopted(12)
        const off = await start(cwd, {
            reads: { ...reads, projectItem: { ...reads.projectItem, response: text({ items: [] }) } },
        })
        assert.match(off.state === "stop" ? off.reason : "", /no item in the configured Project/)
        const odd = await start(cwd, { reads: adopted(12, "Todo", "Someday") })
        assert.match(odd.state === "stop" ? odd.reason : "", /Someday/)
    })

    it("converts a queued Task issue: checks first, then after confirmation an Epic with the Epic Kind", async () => {
        const cwd = repo()
        const task = { ...adopted(12), item: issueRead(12, [kindLabelNames.chore]) }
        // The conversion's hierarchy read comes with the usual ones.
        const asked = await start(cwd, { reads: { item: task.item } })
        assert.ok(asked.state === "readRequired")
        assert.ok(asked.reads.some((read) => read.as === "hierarchy"))
        const reads = { ...task, hierarchy: githubIssueRead("get_parent", 12, { parent: null }) }
        // The checks pass, so it stops for the user's confirmation, naming convert.
        const confirm = await start(cwd, { reads })
        assert.match(confirm.state === "stop" ? confirm.reason : "", /convert: true/)
        const result = await start(cwd, { reads, convert: true, intake })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.facts.origin, "converted")
        assert.deepEqual(result.next[2].arguments.labels, [kindLabelNames.epic])
        assert.equal(result.next.at(-1)?.tool, "read_blockers")
    })

    it("refuses a conversion the checks rule out, before any confirmation, and convert without a Task Kind", async () => {
        const cwd = repo()
        const item = issueRead(12, [kindLabelNames.chore])
        // A sub-issue of an Epic: the parent read decides, and the refusal comes before the user is asked.
        const subIssue = {
            ...adopted(12),
            item,
            hierarchy: githubIssueRead("get_parent", 12, {
                parent: { number: 9, title: "Parent", url: "u", repository: "r", state: "OPEN" },
            }),
            parent: githubIssueRead("get", 9, { number: 9, title: "Parent", labels: [{ name: kindLabelNames.epic }] }),
        }
        const epicTask = await start(cwd, { reads: subIssue })
        assert.match(epicTask.state === "stop" ? epicTask.reason : "", /an Epic's Task/)
        // Started work isn't converted here.
        const started = await start(cwd, {
            reads: {
                ...adopted(12, "In Progress"),
                item,
                hierarchy: githubIssueRead("get_parent", 12, { parent: null }),
            },
        })
        assert.equal(started.state, "stop")
        // Nothing to convert without a Task Kind.
        const plain = await start(cwd, { reads: adopted(12), convert: true })
        assert.match(plain.state === "stop" ? plain.reason : "", /nothing to convert/)
    })

    it("starts a new GitHub Epic from its create: adds it to the Project, then Priority, Planning, and blockers", async () => {
        const cwd = repo()
        const created = {
            tool: "mcp__github__issue_write",
            arguments: { method: "create", ...repository, title: "Rollout", body: "Request." },
            response: text({ url: "https://github.com/example/project/issues/13" }),
        }
        const reads = { item: issueRead(13), created }
        const asked = await start(cwd, { reads, intake })
        assert.match(asked.state === "intakeRequired" ? (asked.ask ?? "") : "", /priority/)
        const result = await start(cwd, { reads, intake: { ...intake, priority: "High" } })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.facts.origin, "new")
        assert.deepEqual(
            result.next.map(
                (call) =>
                    (call.arguments.updated_field as { name?: string })?.name ?? call.arguments.method ?? call.tool,
            ),
            ["add_project_item", "Priority", "Status", "Phase", "read_blockers"],
        )
        // An In Progress item without its create evidence is still refused.
        const resumed = await start(repo(), { reads: adopted(13, "In Progress") })
        assert.equal(resumed.state, "stop")
    })

    it("adopts a queued Linear Project with one save: In Progress, Planning, the lead, and its labels", async () => {
        const cwd = repo("linear")
        const project = (status: string) => ({
            tool: "mcp__linear__get_project",
            arguments: { query: "proj-uuid" },
            response: text({
                id: "P-ENG-1",
                uuid: "proj-uuid",
                name: "Rollout",
                description: "Request.",
                url: "https://linear.app/example/project/rollout",
                createdAt: "2026-12-01T09:00:00.000Z",
                priority: { value: 2, name: "High" },
                status: { name: status },
                leadTeam: { name: "Engineering" },
                labels: [],
            }),
        })
        const asked = await start(cwd, { reads: { item: project("Todo") } })
        assert.ok(asked.state === "readRequired")
        assert.deepEqual(
            asked.reads.map((read) => [read.as, read.list]),
            [["comments", true]],
        )
        assert.equal(asked.also?.length, 1, "the label facts")

        const listing = {
            tool: "mcp__linear__list_comments",
            arguments: { projectId: "proj-uuid", limit: 250 },
            response: text({ comments: [], hasNextPage: false }),
        }
        const catalogLabels = [
            { id: "phase", name: "Phase", isGroup: true, groupType: "singleSelect" as const },
            { id: "planning", name: "Planning", isGroup: false, parentId: "phase" },
            { id: "execution", name: "Execution", isGroup: false, parentId: "phase" },
            { id: "self", name: "Self-Review", isGroup: false, parentId: "phase" },
        ]
        const result = await start(cwd, {
            reads: { item: project("Todo"), comments: [listing] },
            labels: { catalog: catalogLabels, applied: [] },
            intake,
        })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.next[0].tool, "mcp__linear__save_project")
        assert.deepEqual(result.next[0].arguments, {
            id: "proj-uuid",
            state: "In Progress",
            lead: "me",
            labels: ["planning"],
        })
        assert.deepEqual(result.next[1], { tool: "read_blockers", arguments: { item: { project: "proj-uuid" } } })

        const started = await start(repo("linear"), {
            reads: { item: project("In Progress"), comments: [listing] },
            labels: { catalog: catalogLabels, applied: [] },
        })
        assert.match(started.state === "stop" ? started.reason : "", /not queued/)
    })

    it("refuses a Linear Project outside the configured team, and starts a new one from its create", async () => {
        const project = (team: string) => ({
            tool: "mcp__linear__get_project",
            arguments: { query: "new-uuid" },
            response: text({
                id: "P-ENG-2",
                uuid: "new-uuid",
                name: "Rollout",
                url: "https://linear.app/example/project/rollout",
                createdAt: "2026-12-02T09:00:00.000Z",
                priority: { value: 2, name: "High" },
                status: { name: "In Progress" },
                leadTeam: { name: team },
            }),
        })
        const other = await start(repo("linear"), { reads: { item: project("Ops") } })
        assert.match(other.state === "stop" ? other.reason : "", /configured team Engineering/)
        // A Linear issue becomes an Epic on a new Project, never through convert.
        const convert = await start(repo("linear"), { reads: { item: project("Engineering") }, convert: true })
        assert.match(convert.state === "stop" ? convert.reason : "", /Linear issue/)

        const created = {
            tool: "mcp__linear__save_project",
            arguments: { name: "Rollout", team: "Engineering", state: "In Progress" },
            response: text({ uuid: "new-uuid", url: "https://linear.app/example/project/rollout" }),
        }
        // In Progress, but new: the create made it, so its board is already set and only the blocker check is left.
        const result = await start(repo("linear"), {
            reads: { item: project("Engineering"), created },
            intake,
        })
        assert.ok(result.state === "started", JSON.stringify(result))
        assert.equal(result.facts.origin, "new")
        assert.deepEqual(result.next, [{ tool: "read_blockers", arguments: { item: { project: "new-uuid" } } }])
        // An update's evidence isn't a create.
        await assert.rejects(
            start(repo("linear"), {
                reads: { item: project("Engineering"), created: { ...created, arguments: { id: "new-uuid" } } },
            }),
            /updates a Project/,
        )
    })

    it("stops when the tracker is off", async () => {
        const cwd = repo()
        writeProjectConfig(cwd, {
            tracker: { provider: "none" },
            forge: { provider: "github", mcpServer: "github", repository },
        })
        const off = await start(cwd, { reads: { item: issueRead(12) } })
        assert.match(off.state === "stop" ? off.reason : "", /needs the tracker/)
    })
})
