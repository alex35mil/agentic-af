import "./host-runtime.ts"
import { writeProjectConfig } from "./config-fixture.ts"
import { loadIntegrationRoles, requireTracker } from "../workflows/extensions/integrations/config.ts"

import assert from "node:assert/strict"
import * as cp from "node:child_process"
import * as fs from "node:fs"
import * as os from "node:os"
import * as path from "node:path"
import { describe, it } from "node:test"

import { Type } from "typebox"

import {
    acceptTaskList,
    kindLabels,
    linearKindGroup,
    linearPhases,
    phaseValues,
    umbrellaEpic,
} from "./workflow-phase-fixtures.ts"

import { compile, parse, SchemaValidationError } from "../extensions/__lib/schema.ts"
import { entityName, formatBranchName, readyBranch, slugify } from "../workflows/extensions/__lib/domain.ts"
import {
    type EntityStatus,
    readEntityStatus,
    readPlanTaskDirectories,
    taskParent,
} from "../workflows/extensions/__lib/entity.ts"
import { entityRelations } from "../workflows/extensions/__lib/entity-record.ts"
import { refusedStatus, writeEntityStatus, writeRawStatus } from "./fake-daemon.ts"
import { readParent, readPlanTaskProgress } from "../workflows/extensions/__lib/parent.ts"
import { acceptPlanTasks, assertAcceptedTaskList } from "../workflows/extensions/__lib/plan-task-acceptance.ts"
import { parsePlanBranching } from "../workflows/extensions/__lib/plan-tasks.ts"
import { pushUmbrellaBranch, syncUmbrellaBranch } from "../workflows/extensions/__lib/umbrella.ts"
import { runDeliveryCleanup } from "../workflows/extensions/deliverable/cleanup.ts"
import { resolveAnnouncementOrigin } from "../workflows/extensions/integrations/publication/announcement-state.ts"
import type { ProgramRunner } from "../workflows/extensions/__lib/branch.ts"
import { loadProjectConfig, prepareArtifactPersistence } from "../workflows/extensions/__lib/project-config.ts"
import {
    EntityInitializationValidator,
    initializeEntity,
    type InitializedEntity,
    initializeLocalTask,
    preflightEntity,
} from "../workflows/extensions/init/entity.ts"
import { formatInitializedEntity } from "../workflows/extensions/init/index.ts"
import {
    checkTaskParent,
    CheckTaskParentValidator,
    routeTask,
    RouteTaskValidator,
} from "../workflows/extensions/init/route.ts"
import { restoreTask, RestoreTaskValidator } from "../workflows/extensions/init/restore-task.ts"
import type { PartPullRequest } from "../workflows/extensions/integrations/forge/github/task-parts.ts"
import {
    convertGitHubTask,
    convertLinearIssue,
    convertLinearTask,
    preflightIssueConversion,
    preflightTaskConversion,
} from "../workflows/extensions/init/convert.ts"
import { prepareLinearIssueRetirement } from "../workflows/extensions/integrations/issue-retirement.ts"
import { recordResourceIds } from "../workflows/extensions/integrations/resource-ids/resource-ids.ts"
import { resourceIdsFromTrackerObject } from "../workflows/extensions/init/resource-ids.ts"
import { planPublicationMarker } from "../workflows/extensions/integrations/publication/plan-publication.ts"
import { renderProviderBody } from "../workflows/extensions/integrations/publication/projection.ts"
import { workflowMcpCatalog } from "./mcp-catalog-fixture.ts"
import { githubCommentPage, githubReads, linearReads } from "./workflow-issue-reads-fixture.ts"

const repository = { owner: "example", repo: "project" }
const forge = { provider: "github", mcpServer: "github", repository }
const statuses = {
    backlog: "Backlog",
    todo: "Todo",
    inProgress: "In Progress",
    inReview: "In Review",
    done: "Done",
    canceled: "Canceled",
}

function git(cwd: string, args: string[]): string {
    return cp.execFileSync("git", args, { cwd, encoding: "utf-8" }).trim()
}

function temporaryRepository(tracker: "github" | "linear" = "github", format = "identifier-title"): string {
    const directory = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-domain-"))
    git(directory, ["init", "-b", "main"])
    git(directory, ["config", "user.email", "test@example.com"])
    git(directory, ["config", "user.name", "Test"])
    fs.writeFileSync(path.join(directory, "README.md"), "test\n")
    fs.writeFileSync(path.join(directory, ".gitignore"), "/.piton/.local\n")
    git(directory, ["add", "README.md", ".gitignore"])
    git(directory, ["commit", "-m", "initial"])
    fs.mkdirSync(path.join(directory, ".piton"), { recursive: true })
    writeProjectConfig(directory, {
        branchFormat: format,
        tracker:
            tracker === "github"
                ? {
                      provider: "github",
                      mcpServer: "github",
                      repository,
                      project: { owner: "example", ownerType: "user", number: 3 },
                      fields: {
                          status: { field: "Status", values: statuses },
                          phase: { field: "Phase", values: { ...phaseValues } },
                          priority: {
                              scope: "project",
                              field: "Priority",
                              values: ["High", "Low"],
                          },
                      },
                  }
                : {
                      provider: "linear",
                      mcpServer: "linear",
                      team: "Engineering",
                      phase: linearPhases(),
                      statuses: {
                          issues: statuses,
                          projects: { ...statuses, done: "Completed" },
                      },
                  },
        forge,
    })
    prepareArtifactPersistence(directory)
    return directory
}

function issue(number: number) {
    return {
        issueNumber: number,
        issueUrl: `https://github.com/example/project/issues/${number}`,
        projectItemId: 2000 + number,
    }
}

function linearIssue(identifier: string, extra: Record<string, string> = {}) {
    return {
        issueId: `${identifier.toLowerCase()}-uuid`,
        identifier,
        issueUrl: `https://linear.app/example/issue/${identifier}/work`,
        ...extra,
    }
}

// A Task's init input from an issue object: its tracker reads, standalone or under the named Epic. `init`
// turns these into the reads `init_task` takes.
type TaskObject = ReturnType<typeof issue> | ReturnType<typeof linearIssue>
const standalone = (title: string, object: TaskObject) => ({
    entity: "task" as const,
    title,
    slug: slugify(title),
    request: title,
    kind: "chore" as const,
    under: undefined as string | undefined,
    object,
})
const epic = (title: string, object: unknown) => ({
    entity: "epic" as const,
    title,
    slug: slugify(title),
    request: title,
    object,
})
// An Epic Task; `kind` must match its plan section's (planTask defaults to `feature`).
const task = (title: string, epicDir: string, object: TaskObject, kind = "feature") => ({
    entity: "task" as const,
    title,
    slug: slugify(title),
    request: title,
    kind,
    under: epicDir as string | undefined,
    object,
})

/** The tracker reads for a Task issue object, its parent the Epic at `under` or none. */
async function readsFor(cwd: string, object: TaskObject, under: string | undefined) {
    const epic = under ? await readEntityStatus(path.join(cwd, under)) : undefined
    if ("issueNumber" in object) {
        const parent = epic && epic.tracker.provider === "github" ? epic.tracker.external.issueNumber : null
        return githubReads({ number: object.issueNumber, parent })
    }
    // A Linear issue's Project is its own fact; `under` only names the expected Epic.
    const extra = object as { projectId?: string; gitBranchName?: string }
    return linearReads({
        identifier: object.identifier,
        ...(extra.projectId ? { projectId: extra.projectId } : {}),
        ...(extra.gitBranchName ? { gitBranchName: extra.gitBranchName } : {}),
    })
}
// One `## Tasks` section; tagged once issue processing has created or linked its issue, which then
// holds the design. `extra` holds the optional `**Labels:**` and `**Status:**` lines.
const planTask = (title: string, marker?: string, kind = "feature", extra = "") =>
    `### ${marker ? `[${marker}] ` : ""}${title}\n\n**Kind:** \`${kind}\`\n${extra}**Summary:** ${title} summary.\n` +
    (marker ? "" : `\n${title} outcome.\n`)
// An Epic plan: its relation line (absent for `none`), the umbrella branch line once one exists, then its Tasks.
const epicPlan = (relation: "none" | "umbrella" | undefined, umbrella: string | undefined, ...tasks: string[]) =>
    `# Epic\n\n## Overview\n\nPlan.\n\n## Tasks\n\n` +
    (relation ? `**Branch relation:** \`${relation}\`\n` : "") +
    (umbrella ? `**Umbrella branch:** \`${umbrella}\`\n` : "") +
    (relation || umbrella ? "\n" : "") +
    tasks.join("\n")

const catalog = workflowMcpCatalog("github", "linear")

/** Initializes from a test helper's input; the result is typed by the entity it names. */
function init(cwd: string, input: { entity: "epic" }): Promise<InitializedEntity<"epic">>
function init(cwd: string, input: { entity: "task" }): Promise<InitializedEntity<"task">>
function init(cwd: string, input: unknown): Promise<InitializedEntity>
async function init(cwd: string, input: unknown): Promise<InitializedEntity> {
    const value = input as Record<string, unknown>
    const taskInput =
        value.entity === "task" && "object" in value
            ? await (async () => {
                  const { object, under, ...rest } = value as { object: TaskObject; under?: string }
                  return { ...rest, reads: await readsFor(cwd, object, under) }
              })()
            : input
    return await initializeEntity(parse(EntityInitializationValidator, taskInput), { cwd, tools: catalog })
}

/** accept_plan_tasks as the tool runs it, with the repository's configuration. */
function accept(cwd: string, directory: string, runner?: ProgramRunner) {
    return acceptPlanTasks(directory, { root: cwd, projectConfig: loadProjectConfig(cwd), runner })
}

/** Asserts piton's daemon won't keep a damaged status for the entity at `directory`: its write or its read refuses. */
async function assertRefused(cwd: string, directory: string, status: unknown, error: RegExp): Promise<void> {
    assert.match((await refusedStatus(path.join(cwd, directory), status)).message, error)
}

describe("workflow domain", () => {
    it("parses strictly: never strips, converts, or defaults", async () => {
        const validator = compile(
            Type.Object({ name: Type.String(), count: Type.Integer() }, { additionalProperties: false }),
        )
        const value = { name: "a", count: 3 }
        assert.equal(parse(validator, value), value)
        assert.throws(
            () => parse(validator, { ...value, extra: true }),
            (error) => error instanceof SchemaValidationError && /\/extra: unknown field/.test(error.message),
        )
        // An unknown field lists the fields accepted where it appeared, across union branches and nesting.
        assert.throws(
            () => parse(validator, { ...value, extra: true }),
            /\/extra: unknown field \(accepted: name, count\)/,
        )
        const nested = compile(
            Type.Union([
                Type.Object(
                    {
                        kind: Type.Literal("a"),
                        inner: Type.Object({ x: Type.Number() }, { additionalProperties: false }),
                    },
                    { additionalProperties: false },
                ),
                Type.Object({ kind: Type.Literal("b"), y: Type.Number() }, { additionalProperties: false }),
            ]),
        )
        assert.throws(
            () => parse(nested, { kind: "a", inner: { x: 1, z: 2 } }),
            /\/inner\/z: unknown field \(accepted: x\)/,
        )
        assert.throws(() => parse(nested, { kind: "b", y: 1, source: "s" }), /accepted: kind, inner, y/)
        assert.throws(
            () => parse(validator, { ...value, count: "3" }),
            (error) =>
                error instanceof SchemaValidationError &&
                /\/count:/.test(error.message) &&
                error.cause.some((cause) => cause.path === "/count"),
        )
    })

    it("names entities and branches from the tracker reference", async () => {
        assert.equal(slugify("Café workflow!"), "cafe-workflow")
        assert.equal(entityName({ provider: "github", issueNumber: 12 }, "cafe-workflow"), "12-cafe-workflow")
        assert.equal(entityName({ provider: "linear", identifier: "ENG-7" }, "work"), "ENG-7-work")
        assert.equal(
            entityName({ provider: "linear", projectCreatedAt: "2026-10-01T09:00:00Z" }, "rollout"),
            "20261001-rollout",
        )
        assert.throws(
            () => entityName({ provider: "linear", projectCreatedAt: "2026-13-01T00:00:00Z" }, "x"),
            /invalid timestamp/,
        )
        assert.equal(formatBranchName("ENG-7-work", "identifier-title"), "eng-7-work")
        assert.equal(formatBranchName("12-work", "username/identifier-title", "alex"), "alex/12-work")
        assert.throws(() => formatBranchName("12-work", "username/identifier-title"), /configured username/)
        assert.deepEqual(readyBranch("12-work", "main", "generated"), {
            state: "ready",
            name: "12-work",
            start: "main",
            target: "main",
            source: "generated",
        })
    })

    it("accepts only the tracker object that matches each entity", async () => {
        const check = (input: unknown) => EntityInitializationValidator.check(input)
        const base = { entity: "task", title: "Work", slug: "work", request: "Work", kind: "chore" }
        assert.equal(await check({ ...base, reads: githubReads({ number: 1 }) }), true)
        assert.equal(await check({ ...base, reads: linearReads({ identifier: "ENG-1" }) }), true)
        // The reads decide the issue and parent: a Task never takes them as input.
        assert.equal(await check({ ...base, object: issue(1) }), false)
        assert.equal(await check({ ...base, reads: githubReads({ number: 1 }), parent: { kind: "none" } }), false)
        assert.equal(await check({ ...base, reads: {} }), false)
        assert.equal(
            await check(
                epic("Work", {
                    projectId: "p",
                    projectUrl: "https://linear.app/x/project/p",
                    createdAt: "2026-10-01T09:00:00.000Z",
                }),
            ),
            true,
        )
        assert.equal(await check({ ...epic("Work", issue(1)), kind: "feature" }), false)
        assert.equal(await check({ ...base, kind: "review", reads: githubReads({ number: 1 }) }), false)
        assert.equal(await check({ ...base, priority: "High", reads: githubReads({ number: 1 }) }), false)
    })

    it("keeps an adopted item's publication signature out of the brief", async () => {
        const cwd = temporaryRepository()
        try {
            const signed = (footer: string) => ({
                ...standalone("Signed", issue(8)),
                request: `Signed\n\nDo it.\n\n${footer}\n`,
            })
            const created = await init(cwd, signed("<sub>Sent via Pi. Model: x/y.</sub>"))
            const brief = path.join(cwd, created.directory, "brief.md")
            assert.equal(fs.readFileSync(brief, "utf-8"), "# Brief\n\nSigned\n\nDo it.\n")
            fs.rmSync(path.join(cwd, created.directory), { recursive: true })
            git(cwd, ["branch", "-D", created.status.branch.name])
            const linear = await init(cwd, signed("*Sent via Pi. Model: x/y.*"))
            assert.equal(
                fs.readFileSync(path.join(cwd, linear.directory, "brief.md"), "utf-8"),
                "# Brief\n\nSigned\n\nDo it.\n",
            )
            await assert.rejects(
                () => init(cwd, { ...standalone("Only", issue(9)), request: "<sub>Sent via Pi. Model: x/y.</sub>" }),
                /request is empty/,
            )
            assert.equal(fs.existsSync(path.join(cwd, ".piton/.local/tasks/9-only")), false)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("uses the current local branch as default without a remote", async () => {
        const cwd = temporaryRepository()
        try {
            git(cwd, ["switch", "-c", "other-local-branch"])
            const initialized = await init(cwd, standalone("Local only", issue(5)))
            assert.equal(initialized.status.branch.start, "other-local-branch")
            assert.equal(initialized.status.branch.target, "other-local-branch")
            assert.equal(git(cwd, ["remote"]), "")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("initializes a GitHub Epic and Task from their issues with a plan marker", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, epic("Shared workflow", issue(12)))
            assert.equal(created.directory, ".piton/.local/epics/12-shared-workflow")
            const epicStatus = created.status
            assert.equal(epicStatus.entity, "epic")
            // An Epic has a base and no branch until an umbrella plan is accepted.
            assert.equal(epicStatus.base, "main")
            assert.equal("umbrella" in epicStatus, false)
            assert.equal(git(cwd, ["branch", "--list", "12-shared-workflow"]), "")
            assert.deepEqual(epicStatus.tracker, {
                provider: "github",
                repository,
                external: { issueNumber: 12 },
                planComment: { state: "unpublished" },
            })
            // Phase and creation time live on the tracker, never in metadata.
            assert.equal("phase" in epicStatus, false)
            assert.equal("createdAt" in epicStatus, false)
            const epicDir = path.join(cwd, created.directory)
            for (const entry of ["brief.md", "notes.md", "reviews", "scratch", "tasks"])
                assert.ok(fs.existsSync(path.join(epicDir, entry)), entry)
            // The entity's structured data is the daemon's: no metadata file.
            for (const entry of ["pending.md", "status.md", "designs", "metadata.json", "resource-ids.json"])
                assert.equal(fs.existsSync(path.join(epicDir, entry)), false, entry)
            assert.deepEqual(
                created.resourceIds.map((ids) => [ids.scope.kind, ids.scope.entity]),
                [["github-project-item", "12-shared-workflow"]],
            )
            assert.match(formatInitializedEntity(created), /Initialized \.piton\/\.local\/epics\/12-shared-workflow/)

            const epicPath = path.join(epicDir, "epic.md")
            const umbrella = await umbrellaEpic(cwd, epicDir)
            const plan = epicPlan(
                "umbrella",
                "12-shared-workflow",
                planTask("Build it", "#13", "bugfix"),
                planTask("Queued", "#14"),
                planTask("Dropped", "#15", "chore", "**Status:** `canceled`\n"),
                planTask("Later"),
            )
            assert.ok(umbrella.includes("12-shared-workflow"))
            fs.writeFileSync(epicPath, plan)
            await acceptTaskList(epicDir, plan)
            await assert.rejects(() => init(cwd, task("Later", created.directory, issue(16))), /no Task tagged #16/)
            await assert.rejects(() => init(cwd, task("Dropped", created.directory, issue(15), "chore")), /canceled/)
            await assert.rejects(
                () => init(cwd, task("Build it", created.directory, issue(13), "feature")),
                /gives #13 the Kind bugfix, not feature/,
            )

            const built = await init(cwd, task("Build it", created.directory, issue(13), "bugfix"))
            assert.equal(built.directory, ".piton/.local/epics/12-shared-workflow/tasks/13-build-it")
            assert.equal(built.status.branch.name, "13-build-it")
            assert.equal(built.status.branch.start, "12-shared-workflow")
            // The plan section's Kind must match; initialization never rewrites the plan.
            assert.equal(built.status.entity === "task" && built.status.kind, "bugfix")
            assert.equal(fs.readFileSync(epicPath, "utf-8"), plan)
            assert.deepEqual(await readEntityStatus(path.join(cwd, built.directory)), built.status)
            await assert.rejects(
                () => init(cwd, task("Build it", created.directory, issue(13), "bugfix")),
                /#13 already has a local Task directory/,
            )

            const parent = () => readParent(cwd, created.directory)
            const lifecycles = { "#13": "inProgress", "#14": "todo", "#15": "canceled" } as const
            assert.deepEqual(await readPlanTaskProgress(await parent(), lifecycles), {
                parent: "#12",
                items: [
                    {
                        state: "initialized",
                        title: "Build it",
                        lifecycle: "inProgress",
                        task: { marker: "#13", directory: built.directory },
                    },
                    { state: "queued", title: "Queued", lifecycle: "todo", task: { marker: "#14" } },
                    { state: "canceled", title: "Dropped", task: { marker: "#15" } },
                    { state: "unpublished", title: "Later" },
                ],
            })
            assert.equal(
                (await readPlanTaskProgress(await parent(), { ...lifecycles, "#13": "done" })).items[0].state,
                "complete",
            )
            await assert.rejects(
                async () => readPlanTaskProgress(await parent(), { "#13": "done" }),
                /lifecycle is required for #14/,
            )
            // A Task started in another clone has no local directory.
            assert.deepEqual(
                (await readPlanTaskProgress(await parent(), { ...lifecycles, "#14": "inProgress" })).items[1],
                {
                    state: "initialized",
                    title: "Queued",
                    lifecycle: "inProgress",
                    task: { marker: "#14" },
                },
            )

            // The tracker owns the relationship; a lagging local plan doesn't break the Task.
            fs.writeFileSync(epicPath, plan.replace("[#13] ", ""))
            assert.deepEqual(await readEntityStatus(path.join(cwd, built.directory)), built.status)
            fs.writeFileSync(epicPath, plan.replace("[#13]", "[TASK-01KDVDNA00]"))
            await assert.rejects(async () => readPlanTaskProgress(await parent()), /invalid Task marker/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("starts each new Task from the accepted relation and never retargets existing Tasks", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, epic("Feature-flag rollout", issue(20)))
            const epicDir = path.join(cwd, created.directory)
            const epicPath = path.join(epicDir, "epic.md")
            const tasks = [planTask("First Task", "#21"), planTask("Second Task", "#22"), planTask("Third Task", "#23")]
            const write = async (plan: string) => {
                fs.writeFileSync(epicPath, plan)
                await acceptTaskList(epicDir, plan)
            }
            // Under `none` (no relation line), Tasks start from the Epic's base.
            await write(epicPlan(undefined, undefined, ...tasks))
            const first = await init(cwd, task("First Task", created.directory, issue(21)))
            assert.equal(first.status.branch.start, "main")
            assert.equal(first.status.branch.target, "main")

            // Under `umbrella`, they start from and deliver to the umbrella branch.
            await umbrellaEpic(cwd, epicDir)
            const epicBranch = "20-feature-flag-rollout"
            await write(epicPlan("umbrella", epicBranch, ...tasks))
            const second = await init(cwd, task("Second Task", created.directory, issue(22)))
            assert.equal(second.status.branch.start, epicBranch)
            assert.equal(second.status.branch.target, epicBranch)
            // An existing Task keeps its start.
            const firstStatus = await readEntityStatus(path.join(cwd, first.directory))
            assert.ok(firstStatus.entity === "task")
            assert.equal(firstStatus.branch.target, "main")

            // A missing local umbrella branch routes to the sync step; init refuses until it's there.
            git(cwd, ["branch", "-D", epicBranch])
            const routed = await routeTask(
                cwd,
                { target: { kind: "issue", ...githubReads({ number: 23, parent: 20 }), status: "Todo" } },
                catalog,
            )
            assert.equal(routed.route, "planTask")
            assert.ok(routed.route === "planTask" && routed.startsFrom === "umbrella" && routed.start === epicBranch)
            assert.match(routed.next, /sync_umbrella_branch/)
            const third = () => init(cwd, task("Third Task", created.directory, issue(23)))
            await assert.rejects(third, /call sync_umbrella_branch/)
            git(cwd, ["branch", epicBranch, "main"])
            assert.equal((await third()).status.branch.target, epicBranch)

            // Back to `none`: the umbrella branch stays recorded, and new Tasks start from the base again.
            const status = await readEntityStatus(epicDir)
            assert.ok(status.entity === "epic")
            assert.deepEqual(status.umbrella, { name: epicBranch })
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("refuses an umbrella relation whose branch was never created", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, epic("Planning only", issue(30)))
            const epicDir = path.join(cwd, created.directory)
            const plan = epicPlan("umbrella", undefined, planTask("Ship it", "#31"))
            fs.writeFileSync(path.join(epicDir, "epic.md"), plan)
            await acceptTaskList(epicDir, plan)
            await assert.rejects(
                () => init(cwd, task("Ship it", created.directory, issue(31))),
                /records no umbrella branch; accept its plan again/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("names Linear work from its identifier and the Epic from its Project's creation date", async () => {
        const cwd = temporaryRepository("linear", "tracker")
        try {
            const project = {
                projectId: "project-uuid",
                projectUrl: "https://linear.app/example/project/rollout",
                createdAt: "2026-10-01T23:30:00.000-02:00",
            }
            const linearEpic = await init(cwd, epic("Rollout", project))
            assert.equal(linearEpic.directory, ".piton/.local/epics/20261002-rollout")
            assert.equal(linearEpic.status.base, "main")
            assert.ok(linearEpic.status.tracker.provider === "linear")
            assert.deepEqual(linearEpic.status.tracker.external, {
                projectId: "project-uuid",
                createdAt: project.createdAt,
            })
            await assert.rejects(
                () => init(cwd, epic("Rollout", { ...project, projectId: "other-uuid" })),
                /entity directory already exists/,
            )
            assert.equal(
                EntityInitializationValidator.check(epic("Later", { ...project, createdAt: "yesterday" })),
                false,
            )
            const { createdAt: _, ...undated } = project
            assert.equal(EntityInitializationValidator.check(epic("Later", undated)), false)

            const plan = epicPlan(undefined, undefined, planTask("Wire it", "ENG-8"))
            fs.writeFileSync(path.join(cwd, linearEpic.directory, "epic.md"), plan)
            await acceptTaskList(path.join(cwd, linearEpic.directory), plan)
            await assert.rejects(
                () =>
                    init(
                        cwd,
                        task(
                            "Wire it",
                            linearEpic.directory,
                            linearIssue("ENG-8", {
                                projectId: "other",
                                gitBranchName: "alex/eng-8",
                            }),
                        ),
                    ),
                /belongs to the Epic Project other, which this clone doesn't have/,
            )
            await assert.rejects(
                () =>
                    init(
                        cwd,
                        task("Wire it", linearEpic.directory, linearIssue("ENG-8", { projectId: "project-uuid" })),
                    ),
                /gitBranchName/,
            )
            const wired = await init(
                cwd,
                task(
                    "Wire it",
                    linearEpic.directory,
                    linearIssue("ENG-8", {
                        projectId: "project-uuid",
                        gitBranchName: "alex/eng-8-wire-it",
                    }),
                ),
            )
            assert.equal(wired.directory, ".piton/.local/epics/20261002-rollout/tasks/ENG-8-wire-it")
            assert.equal(wired.status.branch.name, "alex/eng-8-wire-it")
            assert.equal(wired.resourceIds[0].scope.entity, "ENG-8-wire-it")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("initializes a local Task without a tracker item under every branch format", async () => {
        const now = new Date("2026-11-17T23:30:00Z")
        const local = { title: "Offline work", slug: "offline-work", request: "Offline work.", kind: "chore" as const }
        for (const [format, branch] of [
            ["identifier-title", "20261117-offline-work"],
            ["username/identifier-title", "alex/20261117-offline-work"],
            ["tracker", "20261117-offline-work"],
        ] as const) {
            const cwd = temporaryRepository("linear")
            try {
                // No tracker at all: a local Task doesn't need one.
                writeProjectConfig(cwd, { branchFormat: format, tracker: { provider: "none" }, username: "alex" })
                prepareArtifactPersistence(cwd)
                const created = await initializeLocalTask(local, { cwd, now })
                assert.equal(created.directory, ".piton/.local/tasks/20261117-offline-work")
                assert.equal(created.status.branch.name, branch)
                assert.equal(created.status.branch.start, "main")
                assert.deepEqual(created.status.tracker, { provider: "local", createdAt: now.toISOString() })
                assert.equal("phase" in created.status, false)
                assert.deepEqual(created.resourceIds, [])
                assert.match(formatInitializedEntity(created), /local/)
                assert.equal(git(cwd, ["rev-parse", "--verify", branch]).length, 40)
                assert.deepEqual(await readEntityStatus(path.join(cwd, created.directory)), created.status)
                await assert.rejects(() => initializeLocalTask(local, { cwd, now }), /already exists/)
            } finally {
                fs.rmSync(cwd, { recursive: true, force: true })
            }
        }
    })

    it("removes the branch a failed initialization created, asking only for its settings", async () => {
        const cwd = temporaryRepository()
        try {
            writeProjectConfig(cwd, { tracker: { provider: "none" } })
            prepareArtifactPersistence(cwd)
            const now = new Date("2026-01-02T00:00:00Z")
            // A Request that is only a publication signature fails after the branch exists.
            const failing = {
                title: "Empty",
                slug: "empty",
                request: "<sub>Sent via Pi. Model: a/b.</sub>",
                kind: "chore" as const,
            }
            const asked: string[][] = []
            const runner: ProgramRunner = async (program) => {
                if (program.kind === "exec") asked.push(program.argv)
                return { kind: "notRun", reason: "declined" }
            }
            await assert.rejects(() => initializeLocalTask(failing, { cwd, now, runner }), /request is empty/)
            assert.equal(git(cwd, ["branch", "--list", "20260102-empty"]), "")
            assert.deepEqual(asked, [], "no settings, no question")

            // Git's own tracking option gives the new branch settings: only their removal asks.
            git(cwd, ["config", "branch.autoSetupMerge", "always"])
            await assert.rejects(() => initializeLocalTask(failing, { cwd, now, runner }), /request is empty/)
            assert.equal(git(cwd, ["branch", "--list", "20260102-empty"]), "")
            assert.deepEqual(asked, [["git", "config", "--local", "--remove-section", "branch.20260102-empty"]])
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("refuses tracker-backed initialization with the tracker off, and local Epics or Tasks", async () => {
        const cwd = temporaryRepository()
        try {
            writeProjectConfig(cwd, { tracker: { provider: "none" } })
            await assert.rejects(
                () => init(cwd, standalone("Tracked", issue(3))),
                /needs the tracker, which is turned off/,
            )
            const created = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local.", kind: "chore" },
                { cwd, now: new Date("2026-01-02T00:00:00Z") },
            )
            const metadata = await readEntityStatus(path.join(cwd, created.directory))
            if (metadata.entity !== "task") assert.fail("expected a Task")
            const epicDirectory = ".piton/.local/epics/20260102-local"
            fs.mkdirSync(path.join(cwd, epicDirectory), { recursive: true })
            const { kind: _kind, parent: _parent, branch, ...epicMetadata } = metadata
            // An Epic needs a tracker item: piton's daemon refuses a local one.
            await assert.rejects(
                () =>
                    writeEntityStatus(path.join(cwd, epicDirectory), {
                        ...epicMetadata,
                        entity: "epic",
                        base: branch.start,
                    } as never),
                /cannot record invalid entity|local_not_task/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("uses static formats for Linear issues and rejects the tracker format on GitHub", async () => {
        const linear = temporaryRepository("linear")
        const github = temporaryRepository("github", "tracker")
        try {
            const created = await init(linear, standalone("Static", linearIssue("ENG-9")))
            assert.equal(created.status.branch.name, "eng-9-static")
            assert.equal(created.status.branch.source, "generated")
            await assert.rejects(
                () =>
                    preflightEntity(
                        {
                            entity: "task",
                            title: "Work",
                            slug: "work",
                            request: "Work",
                            kind: "chore",
                        },
                        { cwd: github },
                    ),
                /requires a Linear tracker/,
            )
            // Linear reads can't initialize a Task on a GitHub tracker.
            await assert.rejects(() => init(github, standalone("Wrong provider", linearIssue("ENG-1"))), /issue_number/)
        } finally {
            fs.rmSync(linear, { recursive: true, force: true })
            fs.rmSync(github, { recursive: true, force: true })
        }
    })

    it("returns the labels to create new work with, from its Kind and selection", async () => {
        const cwd = temporaryRepository()
        try {
            const tracker = requireTracker(loadIntegrationRoles(cwd), "test")
            const area = {
                appliesTo: ["epic", "deliverable"],
                cardinality: "zeroOrMore",
                values: { fe: { name: "Area: FE", color: "#1D76DB", description: "" } },
            }
            writeProjectConfig(cwd, { tracker: { ...tracker, labels: { groups: { ...kindLabels().groups, area } } } })
            const base = { title: "Work", slug: "work", request: "Work" }
            assert.deepEqual(
                (await preflightEntity({ ...base, entity: "task", kind: "chore", labels: { area: ["fe"] } }, { cwd }))
                    .labels,
                ["Area: FE", "Kind: Chore"],
            )
            assert.deepEqual((await preflightEntity({ ...base, entity: "epic" }, { cwd })).labels, ["Kind: Epic"])
            await assert.rejects(
                () => preflightEntity({ ...base, entity: "task", kind: "chore", labels: { area: ["be"] } }, { cwd }),
                /labels: label group "area" has no value "be"/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("creates a Linear Epic without a Kind label, and its Deliverables with one", async () => {
        const cwd = temporaryRepository("linear")
        try {
            const tracker = requireTracker(loadIntegrationRoles(cwd), "test")
            writeProjectConfig(cwd, { tracker: { ...tracker, labels: { groups: { kind: linearKindGroup() } } } })
            const base = { title: "Work", slug: "work", request: "Work" }
            assert.deepEqual((await preflightEntity({ ...base, entity: "epic" }, { cwd })).labels, [])
            assert.deepEqual((await preflightEntity({ ...base, entity: "task", kind: "chore" }, { cwd })).labels, [
                "Kind: Chore",
            ])
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("fails preflight before any tracker create and changes nothing", async () => {
        const cwd = temporaryRepository()
        try {
            const before = git(cwd, ["for-each-ref", "--format=%(refname)"])
            await assert.rejects(
                () =>
                    preflightEntity(
                        { entity: "task", title: "Orphan", slug: "-", request: "Orphan", kind: "feature" },
                        { cwd },
                    ),
                /slug must contain/,
            )
            assert.equal(git(cwd, ["for-each-ref", "--format=%(refname)"]), before)
            assert.equal(fs.existsSync(path.join(cwd, ".piton/.local/tasks")), false)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("rejects an existing branch or directory without deleting it", async () => {
        const cwd = temporaryRepository()
        try {
            git(cwd, ["branch", "40-conflict", "main"])
            await assert.rejects(
                () => init(cwd, standalone("Conflict", issue(40))),
                /workflow branch already exists: 40-conflict/,
            )
            assert.ok(git(cwd, ["show-ref", "--verify", "refs/heads/40-conflict"]))
            assert.equal(fs.existsSync(path.join(cwd, ".piton/.local/tasks/40-conflict")), false)

            const first = await init(cwd, standalone("Kept", issue(41)))
            git(cwd, ["branch", "-D", "41-kept"])
            await assert.rejects(() => init(cwd, standalone("Kept", issue(41))), /entity directory already exists/)
            assert.equal((await readEntityStatus(path.join(cwd, first.directory))).title, "Kept")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("derives a Task's parent from its directory and holds each parent to its invariants", async () => {
        const cwd = temporaryRepository("linear")
        try {
            assert.deepEqual(taskParent(path.join(cwd, ".piton/.local/tasks/ENG-1-work")), { kind: "none" })
            assert.deepEqual(taskParent(path.join(cwd, ".piton/.local/epics/20261002-e/tasks/ENG-1-work")), {
                kind: "epic",
                directory: path.join(cwd, ".piton/.local/epics/20261002-e"),
            })
            // A parent Task's subtasks sit in its `tasks/`, one level only: subtasks are leaves.
            assert.deepEqual(taskParent(path.join(cwd, ".piton/.local/tasks/ENG-0-p/tasks/ENG-1-work")), {
                kind: "task",
                directory: path.join(cwd, ".piton/.local/tasks/ENG-0-p"),
            })
            assert.deepEqual(
                taskParent(path.join(cwd, ".piton/.local/epics/20261002-e/tasks/ENG-0-p/tasks/ENG-1-work")),
                {
                    kind: "task",
                    directory: path.join(cwd, ".piton/.local/epics/20261002-e/tasks/ENG-0-p"),
                },
            )
            for (const misplaced of [
                ".piton/.local/epics/ENG-1-work",
                ".piton/.local/tasks/a/tasks/b/tasks/ENG-1-work",
                ".piton/.local/tasks/a/work/ENG-1-work",
            ])
                assert.throws(() => taskParent(path.join(cwd, misplaced)), /a Task lives under/)

            // The tracker decides: an issue in a Project is that Epic's Task, so with no local Epic it refuses.
            await assert.rejects(
                () => init(cwd, standalone("Work", linearIssue("ENG-1", { projectId: "project-uuid" }))),
                /belongs to the Epic Project project-uuid, which this clone doesn't have; restore the Epic first/,
            )
            const created = await init(cwd, standalone("Work", linearIssue("ENG-1")))
            assert.equal(created.directory, ".piton/.local/tasks/ENG-1-work")
            const status = created.status
            if (status.entity !== "task") assert.fail("expected a Task")
            assert.deepEqual(status.parent, { kind: "none" })
            const directory = path.join(cwd, created.directory)
            for (const [candidate, error] of [
                [{ ...status, design: "0".repeat(64) }, /a standalone Task has no design/],
                [
                    { ...status, parent: { kind: "epic", epic: { provider: "linear", projectId: "p" } } },
                    // piton's daemon has no such Epic, so it never records the parent.
                    /unknown_parent/,
                ],
            ] as const) {
                await assertRefused(cwd, created.directory, candidate, error)
            }

            // An Epic Task can't be local: its Epic created its issue.
            const rollout = await init(
                cwd,
                epic("Rollout", {
                    projectId: "project-uuid",
                    projectUrl: "https://linear.app/example/project/rollout",
                    createdAt: "2026-10-02T09:00:00.000Z",
                }),
            )
            const local = path.join(rollout.directory, "tasks", "20261002-local")
            fs.mkdirSync(path.join(cwd, local), { recursive: true })
            // A local Task's record has no parent, so recording it under the Epic's directory leaves it unparented there.
            await writeEntityStatus(path.join(cwd, local), {
                ...status,
                slug: "local",
                branch: { ...status.branch, name: "20261002-local" },
                parent: { kind: "none" },
                tracker: { provider: "local", createdAt: "2026-10-02T10:00:00.000Z" },
            } as never).catch(() => undefined)
            await assert.rejects(
                () => readEntityStatus(path.join(cwd, local)),
                /lives under|can't be local|unknown_workflow_entity/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("holds a Task that ships in parts to its parts invariants", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, standalone("In parts", issue(52)))
            const directory = path.join(cwd, created.directory)
            const status = created.status
            if (status.entity !== "task") assert.fail("expected Task")
            const intent = { provider: "github", repository, head: status.branch.name, target: "main" }
            const working = { state: "working", branch: status.branch.name }
            await writeEntityStatus(directory, { ...status, parts: { shipped: [], current: working } } as EntityStatus)
            assert.equal((await readEntityStatus(directory)).entity, "task")
            // A shipped part is its PR's record: the prefix check below reads it.
            await entityRelations(directory).pullRequestRecorded({
                directory,
                repository: "example/project",
                number: 1,
                url: "https://github.com/example/project/pull/1",
                head: status.branch.name,
                target: "main",
                part: { title: "First" },
            })
            const cases: Array<[unknown, RegExp]> = [
                // A Task in parts keeps each part's intent in parts, never a whole-Task intent.
                [
                    { ...status, forge: intent, parts: { shipped: [], current: working } },
                    /keeps its PR intent in parts/,
                ],
                [
                    { ...status, parts: { shipped: [], current: { state: "working", branch: "52-other" } } },
                    /first part works on the Task's branch/,
                ],
                [
                    {
                        ...status,
                        parts: {
                            shipped: [
                                {
                                    branch: status.branch.name,
                                    title: "First",
                                    pullRequest: { number: 1, url: "https://github.com/example/project/pull/1" },
                                    outcome: "merged",
                                },
                            ],
                            current: { state: "working", branch: "53-elsewhere" },
                        },
                    },
                    /doesn't start with the Task's prefix 52-/,
                ],
                [
                    { ...status, parts: { shipped: [], current: { ...working, forge: { ...intent } } } },
                    /invalid entity|cannot write invalid entity/,
                ],
            ]
            for (const [candidate, error] of cases) await assertRefused(cwd, created.directory, candidate, error)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("rejects metadata that disagrees with its directory, branch, or PR intent", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, standalone("Invariant checks", issue(50)))
            const directory = path.join(cwd, created.directory)
            const status = created.status
            if (status.entity !== "task") assert.fail("expected Task")
            await writeEntityStatus(directory, { ...status, kind: "audit" })
            const changed = await readEntityStatus(directory)
            assert.equal(changed.entity === "task" ? changed.kind : undefined, "audit")
            const cases: Array<[unknown, RegExp]> = [
                [{ ...status, slug: "Not normalized" }, /slug is not normalized/],
                [{ ...status, slug: "other" }, /directory name does not match/],
                [
                    {
                        ...status,
                        tracker: { ...status.tracker, external: { issueNumber: 51 } },
                    },
                    /directory name does not match/,
                ],
                [{ ...status, branch: { ...status.branch, target: "develop" } }, /branch start\/target/],
                [
                    {
                        ...status,
                        forge: {
                            provider: "github",
                            repository,
                            head: "other",
                            target: "main",
                        },
                    },
                    /forge association/,
                ],
            ]
            for (const [candidate, error] of cases) await assertRefused(cwd, created.directory, candidate, error)
            // Fields the record doesn't hold (the tracker's own state, a foreign ID) can't be written at all.
            for (const extra of [{ state: "inProgress" }, { id: "TASK-01KDVDNA00" }])
                await assert.rejects(
                    () => writeEntityStatus(directory, { ...status, ...extra } as never),
                    /invalid entity/,
                )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("discovers the recorded default branch from existing work", async () => {
        const cwd = temporaryRepository()
        try {
            await init(cwd, standalone("Earlier", issue(60)))
            git(cwd, ["switch", "-c", "work"])
            git(cwd, ["branch", "another"])
            const later = await init(cwd, standalone("Later", issue(61)))
            assert.equal(later.status.branch.start, "main")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })
})

describe("Task routing, parent checks, and restore", () => {
    const route = async (cwd: string, target: unknown) =>
        await routeTask(cwd, parse(RouteTaskValidator, { target }), catalog)
    const queued = { status: "Todo" }
    // A GitHub tracker with the Epic Kind label configured, so a parent issue's labels tell an Epic apart.
    const labelled = (cwd: string) => {
        const tracker = requireTracker(loadIntegrationRoles(cwd), "test")
        writeProjectConfig(cwd, { tracker: { ...tracker, labels: kindLabels() } })
    }
    const reason = (result: unknown) => (result as { reason?: string }).reason
    const strip = <T extends { next?: string }>(result: T) => ({ ...result, next: undefined })

    it("routes GitHub issues by the tracker's parent, asking for each read it needs", async () => {
        const cwd = temporaryRepository()
        try {
            labelled(cwd)
            assert.equal((await route(cwd, { kind: "new" })).route, "new")
            const { issue: get, hierarchy } = githubReads({ number: 5 })
            assert.equal((await route(cwd, { kind: "issue", issue: get, ...queued })).route, "readRequired")
            assert.equal((await route(cwd, { kind: "issue", issue: get, hierarchy, ...queued })).route, "standalone")
            // A sub-issue of an issue that isn't a local Epic needs the parent's labels.
            const sub = githubReads({ number: 5, parent: 9 })
            assert.equal(
                (await route(cwd, { kind: "issue", issue: sub.issue, hierarchy: sub.hierarchy, ...queued })).route,
                "readRequired",
            )
            // Not an Epic: its published plan decides. Without one the sub-issue is standalone.
            assert.deepEqual(
                strip(
                    await route(cwd, {
                        kind: "issue",
                        ...githubReads({ number: 5, parent: 9, parentLabels: [] }),
                        ...queued,
                    }),
                ),
                {
                    route: "readRequired",
                    as: "parentPlan",
                    call: {
                        server: "github",
                        operation: "issue_read",
                        arguments: {
                            method: "get_comments",
                            owner: "example",
                            repo: "project",
                            issue_number: 9,
                            page: 1,
                            perPage: 100,
                        },
                    },
                    next: undefined,
                },
            )
            assert.equal(
                (
                    await route(cwd, {
                        kind: "issue",
                        ...githubReads({ number: 5, parent: 9, parentLabels: [], parentPlan: "none" }),
                        ...queued,
                    })
                ).route,
                "standalone",
            )
            assert.deepEqual(
                strip(
                    await route(cwd, {
                        kind: "issue",
                        ...githubReads({ number: 5, parent: 9, parentLabels: ["Kind: Epic"] }),
                        ...queued,
                    }),
                ),
                { route: "restoreEpic", epic: { provider: "github", issueNumber: 9 }, next: undefined },
            )
            await assert.rejects(
                () =>
                    route(cwd, {
                        kind: "issue",
                        issue: get,
                        hierarchy: githubReads({ number: 6 }).hierarchy,
                        ...queued,
                    }),
                /issue_number must be 5/,
            )
            // Started in another clone: restore it rather than start it twice. Finished work stops.
            assert.deepEqual(
                strip(await route(cwd, { kind: "issue", ...githubReads({ number: 5 }), status: "In Progress" })),
                {
                    route: "restoreTask",
                    parent: { kind: "none" },
                    next: undefined,
                },
            )
            assert.equal(
                reason(await route(cwd, { kind: "issue", ...githubReads({ number: 5 }), status: "Done" })),
                "finished",
            )

            // A local Epic: its Tasks route by their plan marker.
            const created = await init(cwd, epic("Rollout", issue(9)))
            const epicPath = path.join(cwd, created.directory, "epic.md")
            const plan = (relation?: "umbrella") =>
                epicPlan(
                    relation,
                    undefined,
                    planTask("Build", "#5", "bugfix"),
                    planTask("Drop", "#6", "chore", "**Status:** `canceled`\n"),
                    planTask("Later"),
                )
            const write = async (source: string) => {
                fs.writeFileSync(epicPath, source)
                await acceptTaskList(path.join(cwd, created.directory), source)
            }
            await write(plan())
            const child = (number: number) => ({ kind: "issue", ...githubReads({ number, parent: 9 }), ...queued })
            assert.deepEqual(strip(await route(cwd, child(5))), {
                route: "planTask",
                parentDir: created.directory,
                marker: "#5",
                kind: "bugfix",
                start: "main",
                startsFrom: "base",
                next: undefined,
            })
            assert.equal(reason(await route(cwd, child(6))), "canceled")
            assert.equal(reason(await route(cwd, child(7))), "untagged")
            // An accepted umbrella relation with no branch recorded can't start a child.
            await write(plan("umbrella"))
            assert.equal(reason(await route(cwd, child(5))), "routing")
            await write(plan())

            // Another Epic's damaged record never stops routing; only the parent Epic's is read.
            const other = await init(cwd, epic("Other", issue(3)))
            const otherStatus = await readEntityStatus(path.join(cwd, other.directory))
            await writeRawStatus(path.join(cwd, other.directory), { ...otherStatus, base: "" })
            assert.equal((await route(cwd, child(5))).route, "planTask")
            // The parent's own damaged record stops it.
            const parentStatus = await readEntityStatus(path.join(cwd, created.directory))
            await writeRawStatus(path.join(cwd, created.directory), { ...parentStatus, base: "" })
            await assert.rejects(() => route(cwd, child(5)), /invalid entity/)
            await writeRawStatus(path.join(cwd, created.directory), parentStatus)
            fs.rmSync(path.join(cwd, other.directory), { recursive: true })

            // Started Tasks resume, by issue or by path; the Task records the tracker's parent.
            const built = await init(cwd, task("Build", created.directory, issue(5), "bugfix"))
            assert.deepEqual(built.status.entity === "task" && built.status.parent, {
                kind: "epic",
                epic: { provider: "github", issueNumber: 9 },
            })
            assert.deepEqual(strip(await route(cwd, child(5))), {
                route: "resume",
                entityDir: built.directory,
                next: undefined,
            })
            assert.equal((await route(cwd, { kind: "path", path: built.directory })).route, "resume")
            await assert.rejects(() => route(cwd, { kind: "path", path: created.directory }), /is an Epic/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("asks the user when no Epic Kind label tells an Epic from an ordinary parent", async () => {
        const cwd = temporaryRepository()
        try {
            const reads = githubReads({ number: 5, parent: 9, parentLabels: [] })
            assert.equal(reason(await route(cwd, { kind: "issue", ...reads, ...queued })), "unclassified")
            await assert.rejects(
                () => init(cwd, { entity: "task", title: "W", slug: "w", request: "W", kind: "chore", reads }),
                /no Epic Kind label/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("routes Linear issues by their Project", async () => {
        const cwd = temporaryRepository("linear")
        try {
            assert.equal(
                (await route(cwd, { kind: "issue", ...linearReads({ identifier: "ENG-1" }), ...queued })).route,
                "standalone",
            )
            const inProject = {
                kind: "issue",
                ...linearReads({ identifier: "ENG-2", projectId: "project-uuid" }),
                ...queued,
            }
            assert.equal((await route(cwd, inProject)).route, "restoreEpic")
            await assert.rejects(
                () => route(cwd, { ...inProject, hierarchy: githubReads({ number: 1 }).hierarchy }),
                /for GitHub/,
            )
            const created = await init(
                cwd,
                epic("Rollout", {
                    projectId: "project-uuid",
                    projectUrl: "https://linear.app/example/project/rollout",
                    createdAt: "2026-10-02T09:00:00.000Z",
                }),
            )
            const epicDir = path.join(cwd, created.directory)
            const plan = `# Epic\n\n## Tasks\n\n${await umbrellaEpic(cwd, epicDir)}\n${planTask("Wire", "ENG-2")}`
            fs.writeFileSync(path.join(epicDir, "epic.md"), plan)
            await acceptTaskList(epicDir, plan)
            const routed = await route(cwd, inProject)
            assert.equal(routed.route, "planTask")
            assert.equal((routed as { start?: string }).start, path.basename(created.directory))
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("stops a resumed Task whose tracker parent changed", async () => {
        const cwd = temporaryRepository()
        try {
            labelled(cwd)
            const check = async (entityDir: string, reads: unknown) =>
                await checkTaskParent(cwd, parse(CheckTaskParentValidator, { entityDir, reads }), catalog)
            const solo = await init(cwd, standalone("Solo", issue(11)))
            assert.equal((await check(solo.directory, githubReads({ number: 11 }))).state, "unchanged")
            const { issue: get } = githubReads({ number: 11 })
            assert.equal((await check(solo.directory, { issue: get })).state, "readRequired")
            // Moved under an Epic on the tracker: the Task stops; nothing moves it.
            const moved = await check(
                solo.directory,
                githubReads({ number: 11, parent: 30, parentLabels: ["Kind: Epic"] }),
            )
            assert.equal(moved.state, "changed")
            assert.match(
                (moved as { detail: string }).detail,
                /started under no parent \(standalone\), but the tracker now shows the Epic #30/,
            )
            assert.ok(fs.existsSync(path.join(cwd, solo.directory)))
            await assert.rejects(() => check(solo.directory, githubReads({ number: 12 })), /not this Task's issue/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    // A clone with an `origin`, and a second clone that pushes a Task branch to it.
    function withRemote(cwd: string): { origin: string; other: string } {
        const origin = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-origin-"))
        git(origin, ["init", "--bare", "-b", "main"])
        git(cwd, ["remote", "add", "origin", origin])
        git(cwd, ["push", "-q", "origin", "main"])
        const other = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-other-"))
        git(other, ["clone", "-q", origin, "."])
        git(other, ["config", "user.email", "test@example.com"])
        git(other, ["config", "user.name", "Test"])
        return { origin, other }
    }
    function pushBranch(other: string, branch: string) {
        git(other, ["switch", "-q", "-c", branch])
        fs.writeFileSync(path.join(other, "work.txt"), `${branch}\n`)
        git(other, ["add", "work.txt"])
        git(other, ["commit", "-q", "-m", "work"])
        git(other, ["push", "-q", "origin", branch])
    }
    const comments = (number: number, bodies: Array<{ id: number; body: string }> = []) => ({
        tool: "mcp__github__issue_read",
        arguments: { method: "get_comments", ...repository, issue_number: number, perPage: 100 },
        response: {
            content: [
                {
                    type: "text",
                    text: JSON.stringify(
                        bodies.map(({ id, body }) => ({
                            id,
                            body,
                            html_url: `https://github.com/example/project/issues/${number}#issuecomment-${id}`,
                        })),
                    ),
                },
            ],
        },
    })

    it("restores a standalone Task from the tracker and its pushed branch, never guessing the slug", async () => {
        const cwd = temporaryRepository()
        const { origin, other } = withRemote(cwd)
        try {
            labelled(cwd)
            // The stored slug was shortened at start: the branch, not the title, names it.
            const reads = githubReads({
                number: 48,
                title: "Merge one thing into another with an optional parent",
                labels: ["Kind: Feature"],
            })
            const restore = async (fetched: boolean, pages = [comments(48)]) =>
                await restoreTask(cwd, parse(RestoreTaskValidator, { reads, fetched, pages }), catalog)
            assert.deepEqual(await restore(false), { state: "fetchRequired", command: ["git", "fetch", "origin"] })
            await assert.rejects(() => restore(true), /never pushed its work/)
            pushBranch(other, "48-merge-one-thing")
            git(cwd, ["fetch", "-q", "origin"])
            const restored = await restore(true)
            if (restored.state !== "restored") assert.fail("expected a restore")
            assert.equal(restored.directory, ".piton/.local/tasks/48-merge-one-thing")
            assert.equal(restored.branch, "48-merge-one-thing")
            assert.equal(restored.plan, "none")
            const status = await readEntityStatus(path.join(cwd, restored.directory))
            assert.deepEqual(status.entity === "task" && [status.kind, status.parent], ["feature", { kind: "none" }])
            assert.equal(
                git(cwd, ["rev-parse", "48-merge-one-thing"]),
                git(cwd, ["rev-parse", "origin/48-merge-one-thing"]),
            )
            assert.equal(fs.existsSync(path.join(cwd, restored.directory, "plan.md")), false)
            await assert.rejects(() => restore(true), /already has a local Task/)
            // Routing finds it now.
            assert.equal((await route(cwd, { kind: "issue", ...reads, status: "In Progress" })).route, "resume")

            // A second branch matching the same reference is ambiguous.
            pushBranch(other, "49-one")
            git(other, ["switch", "-q", "main"])
            pushBranch(other, "49-two")
            git(cwd, ["fetch", "-q", "origin"])
            await assert.rejects(
                () =>
                    restoreTask(
                        cwd,
                        parse(RestoreTaskValidator, {
                            reads: githubReads({ number: 49, labels: ["Kind: Chore"] }),
                            fetched: true,
                            pages: [comments(49)],
                        }),
                        catalog,
                    ),
                /several remote branches match 49-/,
            )
            // A Task already restored isn't restored again.
            await assert.rejects(
                () =>
                    restoreTask(
                        cwd,
                        parse(RestoreTaskValidator, {
                            reads: githubReads({ number: 48 }),
                            fetched: true,
                            pages: [comments(48)],
                        }),
                        catalog,
                    ),
                /already has a local Task/,
            )
            // A standalone Task's Kind is its single Kind label; none or several, and the user decides.
            pushBranch(other, "50-unlabelled")
            git(cwd, ["fetch", "-q", "origin"])
            for (const labels of [[], ["Kind: Chore", "Kind: Feature"]])
                await assert.rejects(
                    () =>
                        restoreTask(
                            cwd,
                            parse(RestoreTaskValidator, {
                                reads: githubReads({ number: 50, labels }),
                                fetched: true,
                                pages: [comments(50)],
                            }),
                            catalog,
                        ),
                    new RegExp(`needs exactly one Kind label to be restored; it has ${labels.length}`),
                )
        } finally {
            for (const directory of [cwd, origin, other]) fs.rmSync(directory, { recursive: true, force: true })
        }
    })

    it("restores a Task that ships in parts from its part PRs, open or between parts", async () => {
        const cwd = temporaryRepository()
        const { origin, other } = withRemote(cwd)
        try {
            labelled(cwd)
            const reads = githubReads({ number: 60, title: "Ship in steps", labels: ["Kind: Feature"] })
            const part = (number: number, head: string, state: PartPullRequest["state"], closedAt?: string) => ({
                number,
                url: `https://github.com/example/project/pull/${number}`,
                title: `Part ${number}`,
                head,
                base: "main",
                state,
                ...(closedAt ? { closedAt } : {}),
            })
            const restore = async (parts: PartPullRequest[], fetched = true) =>
                await restoreTask(
                    cwd,
                    parse(RestoreTaskValidator, { reads, fetched, pages: [comments(60)] }),
                    catalog,
                    async () => parts,
                )
            const metadata = async (directory: string) => await readEntityStatus(path.join(cwd, directory))
            const remove = (directory: string) => fs.rmSync(path.join(cwd, directory), { recursive: true })

            // Between parts: both head branches were deleted on merge, and nothing on origin is needed.
            const between = await restore([
                part(12, "60-second", "merged", "2026-11-29T12:00:00Z"),
                part(11, "60-ship-in-steps", "merged", "2026-11-28T12:00:00Z"),
                part(13, "60-dropped", "closed", "2026-11-29T13:00:00Z"),
            ])
            assert.equal(between.state, "restoredParts")
            if (between.state !== "restoredParts") return
            assert.deepEqual(between.current, { state: "between" })
            const restored = await metadata(between.directory)
            assert.ok(restored.entity === "task" && restored.parts)
            assert.equal(between.directory, ".piton/.local/tasks/60-ship-in-steps")
            assert.equal(restored.branch.name, "60-ship-in-steps")
            assert.equal("forge" in restored, false)
            assert.deepEqual(
                restored.parts.shipped.map((shipped) => [shipped.branch, shipped.outcome, shipped.pullRequest.number]),
                [
                    ["60-ship-in-steps", "merged", 11],
                    ["60-second", "merged", 12],
                    ["60-dropped", "dropped", 13],
                ],
            )
            assert.deepEqual(restored.parts.current, { state: "between" })
            remove(between.directory)

            // One open part: its branch must be on origin, then it's the current part with its PR's intent and IDs.
            const parts = [part(11, "60-ship-in-steps", "merged", "2026-11-28T12:00:00Z"), part(14, "60-next", "open")]
            assert.deepEqual(await restore(parts, false), {
                state: "fetchRequired",
                command: ["git", "fetch", "origin"],
                resourceIds: [],
            })
            await assert.rejects(() => restore(parts), /origin has no branch 60-next/)
            pushBranch(other, "60-next")
            git(cwd, ["fetch", "-q", "origin"])
            const working = await restore(parts)
            if (working.state !== "restoredParts") assert.fail("expected a parts restore")
            assert.deepEqual(working.current, { state: "working", branch: "60-next", pullRequest: 14 })
            const current = await metadata(working.directory)
            assert.ok(current.entity === "task" && current.parts)
            assert.deepEqual(current.parts.current, {
                state: "working",
                branch: "60-next",
                forge: { provider: "github", repository, head: "60-next", target: "main", title: "Part 14" },
            })
            assert.equal(git(cwd, ["rev-parse", "60-next"]), git(cwd, ["rev-parse", "origin/60-next"]))
            assert.deepEqual(
                working.resourceIds?.map((ids) => [
                    ids.scope.kind,
                    "number" in ids.value ? ids.value.number : undefined,
                ]),
                [["github-pull-request", 14]],
            )
            remove(working.directory)
            git(cwd, ["branch", "-D", "60-next"])

            // Several open parts, a part from another prefix, or another base: the user decides.
            await assert.rejects(
                () => restore([part(14, "60-next", "open"), part(15, "60-other", "open")]),
                /2 open part PRs \(#14, #15\)/,
            )
            await assert.rejects(
                () =>
                    restore([
                        part(11, "60-ship-in-steps", "merged", "2026-11-28"),
                        part(16, "61-stray", "merged", "2026-11-29"),
                    ]),
                /doesn't start with the Task's prefix 60-/,
            )
            await assert.rejects(
                () => restore([{ ...part(11, "60-ship-in-steps", "merged", "2026-11-28"), base: "develop" }]),
                /targets develop, not the Task's base main/,
            )
        } finally {
            for (const directory of [cwd, origin, other]) fs.rmSync(directory, { recursive: true, force: true })
        }
    })

    it("restores an Epic Task under its local Epic with its published plan", async () => {
        const cwd = temporaryRepository()
        const { origin, other } = withRemote(cwd)
        try {
            labelled(cwd)
            const created = await init(cwd, epic("Rollout", issue(9)))
            const epicSource = epicPlan(undefined, undefined, planTask("Build", "#5", "bugfix"))
            fs.writeFileSync(path.join(cwd, created.directory, "epic.md"), epicSource)
            await acceptTaskList(path.join(cwd, created.directory), epicSource)
            pushBranch(other, "5-build")
            git(cwd, ["fetch", "-q", "origin"])
            const plan = "# Plan\n\n## Overview\n\nDo it.\n\n## Steps\n\nOne.\n"
            const source = `${renderProviderBody(plan, { kind: "github-plan-comment", parts: [] })}\n\n${planPublicationMarker("5b2c8f0e-1d3a-4c6b-9e7f-2a4d6c8e0b1f")}`
            const reads = githubReads({ number: 5, parent: 9 })
            const restored = await restoreTask(
                cwd,
                parse(RestoreTaskValidator, { reads, fetched: true, pages: [comments(5, [{ id: 77, body: source }])] }),
                catalog,
            )
            if (restored.state !== "restored") assert.fail("expected a restore")
            assert.equal(restored.directory, path.join(created.directory, "tasks", "5-build"))
            assert.equal(restored.plan, "restored")
            const status = await readEntityStatus(path.join(cwd, restored.directory))
            if (status.entity !== "task" || status.tracker.provider !== "github") assert.fail("expected a GitHub Task")
            assert.equal(status.kind, "bugfix")
            assert.equal(status.tracker.planComment.state, "published")
            assert.match(fs.readFileSync(path.join(cwd, restored.directory, "plan.md"), "utf-8"), /Do it\./)

            // A Task whose Epic this clone lacks refuses: restore the Epic first. (route_task sends only started
            // issues here; queued ones start through init_task.)
            await assert.rejects(
                () =>
                    restoreTask(
                        cwd,
                        parse(RestoreTaskValidator, {
                            reads: githubReads({ number: 6, parent: 40, parentLabels: ["Kind: Epic"] }),
                            fetched: true,
                            pages: [],
                        }),
                        catalog,
                    ),
                /restore the Epic first/,
            )
        } finally {
            for (const directory of [cwd, origin, other]) fs.rmSync(directory, { recursive: true, force: true })
        }
    })
})

describe("Task to Epic conversion", () => {
    const project = {
        projectId: "project-uuid",
        projectUrl: "https://linear.app/example/project/rollout",
        createdAt: "2026-10-02T09:00:00.000Z",
    }
    const write = (directory: string, file: string, text: string) => {
        fs.mkdirSync(path.dirname(path.join(directory, file)), { recursive: true })
        fs.writeFileSync(path.join(directory, file), text)
    }
    const labelled = (cwd: string) => {
        const tracker = requireTracker(loadIntegrationRoles(cwd), "test")
        writeProjectConfig(cwd, { tracker: { ...tracker, labels: kindLabels() } })
    }

    it("turns a planned GitHub Task into the Epic on the same issue, keeping its name and plan comment and deleting its empty branch", async () => {
        const cwd = temporaryRepository()
        try {
            labelled(cwd)
            const started = await init(cwd, standalone("Sessions", issue(8)))
            const taskDir = path.join(cwd, started.directory)
            const status = await readEntityStatus(taskDir)
            assert.ok(status.entity === "task")
            const comment = {
                state: "published" as const,
                token: "e3a42a1c-d263-464d-b07f-e7ebe062d12b",
                id: 77,
                url: "https://github.com/example/project/issues/8#issuecomment-77",
            }
            assert.ok(status.tracker.provider === "github")
            await writeEntityStatus(taskDir, { ...status, tracker: { ...status.tracker, planComment: comment } })
            await write(taskDir, "plan.md", "# Plan\n")
            await write(taskDir, "pending.md", "# Pending\n")
            await write(taskDir, "scratch/probe.txt", "probe\n")
            await write(taskDir, "reviews/plan-001/review.md", "ok\n")
            await recordResourceIds(
                taskDir,
                resourceIdsFromTrackerObject(
                    { provider: "github", ...issue(8) },
                    requireTracker(loadIntegrationRoles(cwd), "test"),
                    path.basename(taskDir),
                ),
            )

            const preview = await preflightTaskConversion(cwd, started.directory)
            assert.equal(preview.epic, ".piton/.local/epics/8-sessions")
            assert.deepEqual(preview.removed, ["designs", "reviews/plan-001"])
            assert.deepEqual(
                preview.movedToScratch.map((move) => move.to),
                ["scratch/task-pending.md", "scratch/task-plan.md"],
            )

            const converted = await convertGitHubTask(started.directory, { cwd })
            const epicDir = path.join(cwd, converted.directory)
            const epic = await readEntityStatus(epicDir)
            assert.ok(epic.entity === "epic")
            assert.equal(epic.base, status.branch.start)
            assert.equal("umbrella" in epic, false)
            assert.ok(epic.tracker.provider === "github")
            assert.deepEqual(epic.tracker.planComment, comment)
            assert.ok(!fs.existsSync(taskDir))
            assert.deepEqual(converted.leftOver, [])
            assert.equal(fs.readFileSync(path.join(epicDir, "scratch/task-plan.md"), "utf-8"), "# Plan\n")
            assert.equal(fs.readFileSync(path.join(epicDir, "scratch/probe.txt"), "utf-8"), "probe\n")
            assert.ok(fs.existsSync(path.join(epicDir, "brief.md")))
            assert.deepEqual(fs.readdirSync(path.join(epicDir, "reviews")), [])
            assert.ok(!fs.existsSync(path.join(epicDir, "pending.md")))
            assert.equal(git(cwd, ["branch", "--list", status.branch.name]), "")

            // The converted issue never starts as a Task again: not by route, init, or restore.
            const reads = githubReads({ number: 8 })
            const routed = await routeTask(
                cwd,
                parse(RouteTaskValidator, { target: { kind: "issue", ...reads, status: "In Progress" } }),
                catalog,
            )
            assert.equal(routed.route, "blocked")
            assert.equal((routed as { reason?: string }).reason, "epic")
            await assert.rejects(
                () =>
                    initializeEntity(
                        parse(EntityInitializationValidator, {
                            entity: "task",
                            title: "S",
                            slug: "s",
                            request: "S",
                            kind: "chore",
                            reads,
                        }),
                        { cwd, tools: catalog },
                    ),
                /converted to the Epic/,
            )
            await assert.rejects(
                () => restoreTask(cwd, parse(RestoreTaskValidator, { reads, fetched: true, pages: [] }), catalog),
                /converted to the Epic/,
            )
            // Another clone tells it from the Epic Kind label.
            const labelledReads = githubReads({ number: 9, labels: ["Kind: Epic"] })
            const other = await routeTask(
                cwd,
                parse(RouteTaskValidator, { target: { kind: "issue", ...labelledReads, status: "Todo" } }),
                catalog,
            )
            assert.equal((other as { reason?: string }).reason, "epic")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("refuses a Task that's implemented, submitted, mid-publication, an Epic's, or local", async () => {
        const cwd = temporaryRepository()
        try {
            const started = await init(cwd, standalone("Work", issue(5)))
            const taskDir = path.join(cwd, started.directory)
            const status = await readEntityStatus(taskDir)
            assert.ok(status.entity === "task" && status.tracker.provider === "github")

            await writeEntityStatus(taskDir, {
                ...status,
                tracker: {
                    ...status.tracker,
                    planComment: { state: "pending", token: "e3a42a1c-d263-464d-b07f-e7ebe062d12b" },
                },
            })
            await assert.rejects(() => preflightTaskConversion(cwd, started.directory), /publication is in flight/)
            await writeEntityStatus(taskDir, {
                ...status,
                forge: { provider: "github", repository, head: status.branch.name, target: "main" },
            })
            await assert.rejects(() => preflightTaskConversion(cwd, started.directory), /PR intent/)
            await writeEntityStatus(taskDir, {
                ...status,
                parts: { shipped: [], current: { state: "working", branch: status.branch.name } },
            })
            await assert.rejects(() => preflightTaskConversion(cwd, started.directory), /ships in parts/)
            await writeEntityStatus(taskDir, status)

            git(cwd, ["switch", status.branch.name])
            fs.writeFileSync(path.join(cwd, "notes.txt"), "untracked\n")
            assert.equal(
                (await preflightTaskConversion(cwd, started.directory)).state,
                "ready",
                "untracked files aren't work",
            )
            fs.writeFileSync(path.join(cwd, "README.md"), "changed\n")
            await assert.rejects(() => preflightTaskConversion(cwd, started.directory), /uncommitted changes/)
            git(cwd, ["commit", "-am", "work"])
            await assert.rejects(() => convertGitHubTask(started.directory, { cwd }), /1 commit\(s\)/)
            assert.ok(fs.existsSync(taskDir), "a refused conversion leaves the Task")
            git(cwd, ["switch", "main"])

            const created = await init(cwd, epic("Rollout", issue(9)))
            const epicSource = epicPlan(undefined, undefined, planTask("Build", "#6"))
            fs.writeFileSync(path.join(cwd, created.directory, "epic.md"), epicSource)
            await acceptTaskList(path.join(cwd, created.directory), epicSource)
            const child = await init(cwd, task("Build", created.directory, issue(6)))
            await assert.rejects(
                () => preflightTaskConversion(cwd, child.directory),
                /an Epic can't sit inside an Epic/,
            )

            writeProjectConfig(cwd, { tracker: { provider: "none" } })
            prepareArtifactPersistence(cwd)
            const local = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local", kind: "chore" },
                { cwd, now: new Date("2026-01-02T00:00:00Z") },
            )
            await assert.rejects(() => preflightTaskConversion(cwd, local.directory), /needs a tracker item/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("leaves the Task intact when building the Epic fails", async () => {
        const cwd = temporaryRepository()
        try {
            const started = await init(cwd, standalone("Sessions", issue(8)))
            const taskDir = path.join(cwd, started.directory)
            await write(taskDir, "plan.md", "# Plan\n")
            // An unreadable scratch file fails the build after the brief and notes landed.
            const unreadable = path.join(taskDir, "scratch", "secret")
            fs.writeFileSync(unreadable, "x")
            fs.chmodSync(unreadable, 0o000)
            try {
                await assert.rejects(() => convertGitHubTask(started.directory, { cwd }), /EACCES/)
            } finally {
                fs.chmodSync(unreadable, 0o644)
            }
            assert.ok(!fs.existsSync(path.join(cwd, ".piton/.local/epics/8-sessions")))
            assert.equal(fs.readFileSync(path.join(taskDir, "plan.md"), "utf-8"), "# Plan\n")
            assert.equal((await readEntityStatus(taskDir)).entity, "task")

            // An existing Epic directory of the same name is never merged into or overwritten.
            fs.rmSync(path.join(taskDir, "scratch", "secret"))
            const existing = path.join(cwd, ".piton/.local/epics/8-sessions")
            await write(existing, "marker", "theirs\n")
            await assert.rejects(
                () => preflightTaskConversion(cwd, started.directory),
                /entity directory already exists/,
            )
            await assert.rejects(() => convertGitHubTask(started.directory, { cwd }), /entity directory already exists/)
            assert.deepEqual(fs.readdirSync(existing), ["marker"])
            assert.equal((await readEntityStatus(taskDir)).entity, "task")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("turns a Linear Task into an Epic on a new Project, deleting its empty branch, and retires the issue", async () => {
        const cwd = temporaryRepository("linear")
        try {
            const started = await init(cwd, standalone("Sessions", linearIssue("ENG-4")))
            const branch = started.status.branch.name
            const preview = await preflightTaskConversion(cwd, started.directory)
            assert.deepEqual(preview.branch, { deleted: branch })
            git(cwd, ["switch", branch])
            await assert.rejects(
                () => convertLinearTask({ entityDir: started.directory, object: project }, { cwd, tools: catalog }),
                /checked out/,
            )
            git(cwd, ["switch", "main"])

            // A taken Epic name refuses before anything is written.
            const epicName = "20261002-sessions"
            const taken = path.join(cwd, ".piton/.local/epics", epicName)
            await write(taken, "marker", "theirs\n")
            await assert.rejects(
                () => convertLinearTask({ entityDir: started.directory, object: project }, { cwd, tools: catalog }),
                /entity directory already exists/,
            )
            assert.deepEqual(fs.readdirSync(taken), ["marker"])
            assert.equal(git(cwd, ["branch", "--list", epicName]), "")
            assert.equal((await readEntityStatus(path.join(cwd, started.directory))).entity, "task")
            fs.rmSync(taken, { recursive: true })

            const converted = await convertLinearTask(
                { entityDir: started.directory, object: project },
                { cwd, tools: catalog },
            )
            assert.equal(converted.directory, ".piton/.local/epics/20261002-sessions")
            const epic = await readEntityStatus(path.join(cwd, converted.directory))
            assert.ok(epic.entity === "epic")
            assert.deepEqual(epic.convertedFrom, { issueId: "eng-4-uuid", identifier: "ENG-4" })
            assert.equal(epic.base, "main")
            assert.equal(git(cwd, ["branch", "--list", branch]), "")
            assert.equal(git(cwd, ["branch", "--list", epicName]), "")
            assert.ok(!fs.existsSync(path.join(cwd, started.directory)))
            await recordResourceIds(path.join(cwd, converted.directory), converted.resourceIds)

            // The issue now routes to its Epic, never back to a Task.
            const routed = await routeTask(
                cwd,
                parse(RouteTaskValidator, {
                    target: { kind: "issue", ...linearReads({ identifier: "ENG-4" }), status: "Canceled" },
                }),
                catalog,
            )
            assert.equal((routed as { reason?: string }).reason, "epic")

            const labels = {
                catalog: [
                    { id: "phase", name: "Phase", isGroup: true, groupType: "singleSelect" as const },
                    { id: "planning", name: "Planning", isGroup: false, parentId: "phase" },
                    { id: "execution", name: "Execution", isGroup: false, parentId: "phase" },
                    { id: "self-review", name: "Self-Review", isGroup: false, parentId: "phase" },
                    { id: "customer", name: "Customer", isGroup: false },
                ],
                applied: ["planning", "customer"],
            }
            const read = (uuid: string, status: string) => ({
                tool: "mcp__linear__get_issue",
                arguments: { id: uuid },
                response: {
                    content: [
                        { type: "text", text: JSON.stringify({ id: "ENG-4", uuid, status, team: "Engineering" }) },
                    ],
                },
            })
            const retirement = await prepareLinearIssueRetirement(
                cwd,
                { entityDir: converted.directory, issue: read("eng-4-uuid", "In Progress"), labels },
                catalog,
            )
            assert.deepEqual(
                retirement.calls.map((call) => call.tool),
                ["mcp__linear__save_issue", "mcp__linear__save_comment"],
            )
            assert.deepEqual(retirement.calls[0].arguments, {
                id: "eng-4-uuid",
                state: "Canceled",
                labels: ["customer"],
            })
            assert.match(String(retirement.calls[1].arguments.body), /linear\.app\/example\/project\/rollout/)
            const rerun = await prepareLinearIssueRetirement(
                cwd,
                {
                    entityDir: converted.directory,
                    issue: read("eng-4-uuid", "Canceled"),
                    labels: { ...labels, applied: ["customer"] },
                },
                catalog,
            )
            assert.deepEqual(
                rerun.calls.map((call) => call.tool),
                ["mcp__linear__save_comment"],
            )
            await assert.rejects(
                () =>
                    prepareLinearIssueRetirement(
                        cwd,
                        { entityDir: converted.directory, issue: read("eng-9-uuid", "Todo"), labels },
                        catalog,
                    ),
                /id must be "eng-4-uuid"/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("checks a queued issue before anything is created, and converts a Linear one onto its Project", async () => {
        const cwd = temporaryRepository()
        try {
            labelled(cwd)
            const check = async (reads: unknown, status = "Todo") =>
                await preflightIssueConversion(cwd, { ...(reads as object), status } as never, catalog)
            assert.equal((await check(githubReads({ number: 5 }))).state, "ready")
            assert.equal((await check({ issue: githubReads({ number: 5 }).issue })).state, "readRequired")
            // A failed check is a typed refusal with its reason, never an error.
            const refused = (result: Awaited<ReturnType<typeof check>>) =>
                result.state === "refused" ? result.reason : ""
            assert.match(
                refused(await check(githubReads({ number: 5, parent: 9, parentLabels: ["Kind: Epic"] }))),
                /an Epic's Task/,
            )
            assert.match(refused(await check(githubReads({ number: 5 }), "In Progress")), /started work/)
            assert.match(refused(await check(githubReads({ number: 5, labels: ["Kind: Epic"] }))), /it's an Epic/)
            // Invalid evidence still throws: a hierarchy read for another issue.
            const reads = githubReads({ number: 5 })
            await assert.rejects(() =>
                check({
                    ...reads,
                    hierarchy: { ...reads.hierarchy, arguments: { ...reads.hierarchy.arguments, issue_number: 6 } },
                }),
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
        const linear = temporaryRepository("linear")
        try {
            const epicTask = await preflightIssueConversion(
                linear,
                { ...linearReads({ identifier: "ENG-2", projectId: "p" }), status: "Todo" },
                catalog,
            )
            assert.match(epicTask.state === "refused" ? epicTask.reason : "", /an Epic's Task/)
            const reads = linearReads({ identifier: "ENG-3" })
            const converted = await convertLinearIssue(
                { title: "Rollout", slug: "rollout", request: "Rollout", object: project, reads, status: "Backlog" },
                { cwd: linear, tools: catalog },
            )
            assert.equal(converted.directory, ".piton/.local/epics/20261002-rollout")
            assert.ok(converted.status.entity === "epic")
            assert.deepEqual(converted.status.convertedFrom, { issueId: "eng-3-uuid", identifier: "ENG-3" })
            await assert.rejects(
                () =>
                    convertLinearIssue(
                        {
                            title: "Again",
                            slug: "again",
                            request: "Again",
                            object: { ...project, projectId: "other" },
                            reads,
                            status: "Backlog",
                        },
                        { cwd: linear, tools: catalog },
                    ),
                /converted to the Epic/,
            )
        } finally {
            fs.rmSync(linear, { recursive: true, force: true })
        }
    })

    it("keeps a converted-from record off a GitHub Epic", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, epic("Rollout", issue(9)))
            const directory = path.join(cwd, created.directory)
            const status = await readEntityStatus(directory)
            await assertRefused(
                cwd,
                created.directory,
                { ...status, convertedFrom: { issueId: "x", identifier: "ENG-1" } },
                /only a Linear Epic/,
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })
})

describe("Parent Tasks", () => {
    const route = async (cwd: string, target: unknown) =>
        await routeTask(cwd, parse(RouteTaskValidator, { target }), catalog)
    const queued = { status: "Todo" }
    const strip = <T extends { next?: string }>(result: T) => ({ ...result, next: undefined })
    // A Task plan whose `## Subtasks` lists the given sections.
    const subtaskPlan = (...sections: string[]) =>
        `# Plan\n\n## Overview\n\nSplit the work.\n\n## Subtasks\n\n${sections.join("\n")}`
    // A saved plan round as review_task leaves it: finished, with the text it reviewed.
    const reviewed = (taskDir: string, round: number, candidate: string) => {
        const roundDir = path.join(taskDir, "reviews", `plan-${round.toString().padStart(3, "0")}`)
        fs.mkdirSync(roundDir, { recursive: true })
        fs.writeFileSync(path.join(roundDir, "pass.json"), JSON.stringify({ kind: "verification", of: 1 }))
        fs.writeFileSync(path.join(roundDir, "outcome.json"), JSON.stringify({ exitCode: 0, signoff: "approved" }))
        fs.writeFileSync(path.join(roundDir, "candidate.md"), candidate)
    }
    // A standalone Task that accepted a reviewed subtask list and became a parent Task.
    async function parentTask(cwd: string, object: TaskObject, plan: string) {
        const started = await init(cwd, standalone("Split", object))
        const taskDir = path.join(cwd, started.directory)
        fs.writeFileSync(path.join(taskDir, "plan.md"), plan)
        reviewed(taskDir, 1, plan)
        const accepted = await accept(cwd, taskDir)
        return { started, taskDir, accepted }
    }

    it("turns a Task whose reviewed plan lists subtasks into a parent Task with no branch", async () => {
        const cwd = temporaryRepository()
        try {
            const plan = subtaskPlan(
                planTask("Parse"),
                planTask("Wire", undefined, "chore", "**Blocked by:** `Parse`\n"),
            )
            const started = await init(cwd, standalone("Split", issue(30)))
            const taskDir = path.join(cwd, started.directory)
            const branch = started.status.branch.name
            git(cwd, ["switch", branch])
            fs.writeFileSync(path.join(taskDir, "plan.md"), plan)
            await assert.rejects(accept(cwd, taskDir), /no plan review has run/)
            reviewed(taskDir, 1, plan)

            // Work of its own stays: a parent Task has no branch to keep it on.
            fs.writeFileSync(path.join(cwd, "work.txt"), "work\n")
            git(cwd, ["add", "work.txt"])
            git(cwd, ["commit", "-qm", "work"])
            await assert.rejects(accept(cwd, taskDir), /has 1 commit\(s\) of its own/)
            git(cwd, ["reset", "-q", "--hard", "main"])

            const accepted = await accept(cwd, taskDir)
            assert.equal(accepted.state, "becameParent")
            // The checked-out branch was switched off and deleted; its start is the subtasks' base.
            assert.equal(git(cwd, ["branch", "--show-current"]), "main")
            assert.equal(git(cwd, ["branch", "--list", branch]), "")
            const status = await readEntityStatus(taskDir)
            assert.ok(status.entity === "parentTask")
            assert.equal(status.base, "main")
            assert.equal(status.accepted.relation, "none")
            assert.deepEqual(
                status.accepted.tasks.map((task) => [task.title, task.blockedBy]),
                [
                    ["Parse", []],
                    ["Wire", ["Parse"]],
                ],
            )
            assert.equal("branch" in status, false)

            // A changed list needs another review; a reviewed one is accepted without touching the entity type.
            const changed = subtaskPlan(planTask("Parse"), planTask("Wire"), planTask("Docs"))
            fs.writeFileSync(path.join(taskDir, "plan.md"), changed)
            await assert.rejects(accept(cwd, taskDir), /changed after plan-001[\s\S]*added "Docs"/)
            reviewed(taskDir, 2, changed)
            assert.equal((await accept(cwd, taskDir)).state, "accepted")

            // A parent Task has no branch to deliver: branch operations refuse it by type.
            await assert.rejects(
                runDeliveryCleanup(
                    {
                        entityDir: started.directory,
                        merge: {
                            kind: "github-pr",
                            source: "pull_request_read:get",
                            repository,
                            pullRequestNumber: 1,
                            merged: true,
                            mergedAt: "2026-10-01T00:00:00Z",
                            head: branch,
                            headCommitSha: "0".repeat(40),
                            base: "main",
                        },
                    },
                    { cwd },
                ),
                /this parent Task has no umbrella branch/,
            )
            await assert.rejects(() => preflightTaskConversion(cwd, started.directory), /is a parent Task/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("refuses subtasks from a subtask, a local Task, or a submitted Task", async () => {
        const cwd = temporaryRepository()
        try {
            const plan = subtaskPlan(planTask("Parse"))
            const local = await initializeLocalTask(
                { title: "Local", slug: "local", request: "Local work.", kind: "chore" },
                { cwd },
            )
            const localDir = path.join(cwd, local.directory)
            fs.writeFileSync(path.join(localDir, "plan.md"), plan)
            reviewed(localDir, 1, plan)
            await assert.rejects(accept(cwd, localDir), /a local Task can't list subtasks/)

            const started = await init(cwd, standalone("Split", issue(31)))
            const taskDir = path.join(cwd, started.directory)
            const status = await readEntityStatus(taskDir)
            assert.ok(status.entity === "task")
            await writeEntityStatus(taskDir, {
                ...status,
                forge: { provider: "github", repository, head: status.branch.name, target: "main" },
            })
            fs.writeFileSync(path.join(taskDir, "plan.md"), plan)
            reviewed(taskDir, 1, plan)
            await assert.rejects(accept(cwd, taskDir), /it's submitted/)
            await writeEntityStatus(taskDir, {
                ...status,
                parts: { shipped: [], current: { state: "working", branch: status.branch.name } },
            })
            await assert.rejects(accept(cwd, taskDir), /ships in parts/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("routes, starts, and restores subtasks under a parent Task, one level only", async () => {
        const cwd = temporaryRepository()
        try {
            const { started, taskDir } = await parentTask(
                cwd,
                issue(40),
                subtaskPlan(
                    planTask("Parse", "#41", "bugfix"),
                    planTask("Drop", "#42", "chore", "**Status:** `canceled`\n"),
                ),
            )
            const sub = (number: number) => ({ kind: "issue", ...githubReads({ number, parent: 40 }), ...queued })
            // The local parent Task decides: no parent read is needed.
            assert.deepEqual(strip(await route(cwd, sub(41))), {
                route: "planTask",
                parentDir: started.directory,
                marker: "#41",
                kind: "bugfix",
                start: "main",
                startsFrom: "base",
                next: undefined,
            })
            assert.equal(((await route(cwd, sub(42))) as { reason?: string }).reason, "canceled")
            assert.equal(((await route(cwd, sub(43))) as { reason?: string }).reason, "untagged")

            const subtask = await initializeEntity(
                parse(EntityInitializationValidator, {
                    entity: "task",
                    title: "Parse",
                    slug: "parse",
                    request: "Parse.",
                    kind: "bugfix",
                    reads: githubReads({ number: 41, parent: 40 }),
                }),
                { cwd, tools: catalog },
            )
            assert.equal(subtask.directory, `${started.directory}/tasks/41-parse`)
            assert.ok(subtask.status.entity === "task")
            assert.equal(subtask.status.branch.start, "main")
            assert.deepEqual(subtask.status.entity === "task" && subtask.status.parent, {
                kind: "task",
                task: { provider: "github", issueNumber: 40 },
            })
            assert.equal((await route(cwd, sub(41))).route, "resume")
            // The parent Task's subtask directory reads through the plan Task scan, like an Epic's.
            assert.deepEqual([...(await readPlanTaskDirectories(taskDir))], [["#41", subtask.directory]])
            // A subtask's plan.md update to its parent's plan names it as the origin; another Task can't.
            const parentStatus = await readEntityStatus(taskDir)
            assert.equal(
                await resolveAnnouncementOrigin(cwd, cwd, taskDir, parentStatus, {
                    kind: "task",
                    entityDir: subtask.directory,
                }),
                "#41",
            )
            const other = await init(cwd, standalone("Other", issue(44)))
            await assert.rejects(
                () =>
                    resolveAnnouncementOrigin(cwd, cwd, taskDir, parentStatus, {
                        kind: "task",
                        entityDir: other.directory,
                    }),
                /one of this parent Task's Tasks/,
            )

            // A sub-issue of a subtask has no place: subtasks are leaves.
            const deep = await route(cwd, { kind: "issue", ...githubReads({ number: 50, parent: 41 }), ...queued })
            assert.equal((deep as { reason?: string }).reason, "depth")
            // A subtask's plan can't list subtasks of its own.
            const leafDir = path.join(cwd, subtask.directory)
            const leafPlan = subtaskPlan(planTask("Deeper"))
            fs.writeFileSync(path.join(leafDir, "plan.md"), leafPlan)
            reviewed(leafDir, 1, leafPlan)
            await assert.rejects(accept(cwd, leafDir), /subtasks are leaves/)
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("tells a parent Task this clone doesn't have from an ordinary issue by its published plan", async () => {
        const cwd = temporaryRepository()
        try {
            const tracker = requireTracker(loadIntegrationRoles(cwd), "test")
            writeProjectConfig(cwd, { tracker: { ...tracker, labels: kindLabels() } })
            const plan = subtaskPlan(planTask("Parse", "#61"))
            const reads = (parentPlan: "none" | string) =>
                githubReads({ number: 61, parent: 60, parentLabels: ["Kind: Feature"], parentPlan })
            assert.equal((await route(cwd, { kind: "issue", ...reads("none"), ...queued })).route, "standalone")
            // A plan without `## Subtasks` leaves the parent an ordinary issue too.
            assert.equal(
                (
                    await route(cwd, {
                        kind: "issue",
                        ...reads("# Plan\n\n## Overview\n\nJust work.\n\n## Steps\n\nDo it.\n"),
                        ...queued,
                    })
                ).route,
                "standalone",
            )
            assert.deepEqual(strip(await route(cwd, { kind: "issue", ...reads(plan), ...queued })), {
                route: "restoreParentTask",
                task: { provider: "github", issueNumber: 60 },
                next: undefined,
            })

            // Restore the parent Task from its own issue and plan alone: no branch, nothing to fetch.
            const restored = await restoreTask(
                cwd,
                parse(RestoreTaskValidator, {
                    reads: githubReads({ number: 60, title: "Split work", labels: ["Kind: Feature"] }),
                    fetched: false,
                    pages: [githubCommentPage(60, plan)],
                }),
                catalog,
            )
            assert.equal(restored.state, "restoredParent")
            const status = await readEntityStatus(
                path.join(cwd, restored.state === "restoredParent" ? restored.directory : ""),
            )
            assert.ok(status.entity === "parentTask")
            assert.equal(status.base, "main")
            assert.deepEqual(
                status.accepted.tasks.map((task) => task.title),
                ["Parse"],
            )
            // Now local, the parent Task routes its subtask without another read.
            assert.equal(
                (await route(cwd, { kind: "issue", ...githubReads({ number: 61, parent: 60 }), ...queued })).route,
                "planTask",
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("routes a Linear sub-issue by its parentId before the Project it inherits", async () => {
        const cwd = temporaryRepository("linear")
        try {
            // A sub-issue in a Project: Linear put it there with its parent, so parentId decides.
            const subtask = linearReads({ identifier: "ENG-2", projectId: "project-uuid", parentId: "ENG-1" })
            assert.deepEqual(strip(await route(cwd, { kind: "issue", ...subtask, ...queued })), {
                route: "readRequired",
                as: "parent",
                call: { server: "linear", operation: "get_issue", arguments: { id: "ENG-1" } },
                next: undefined,
            })
            const parentRead = {
                tool: "mcp__linear__get_issue",
                arguments: { id: "ENG-1" },
                response: {
                    content: [
                        {
                            type: "text",
                            text: JSON.stringify({
                                id: "ENG-1",
                                uuid: "eng-1-uuid",
                                title: "Split",
                                url: "https://linear.app/example/issue/ENG-1/split",
                            }),
                        },
                    ],
                },
            }
            const withParent = await route(cwd, { kind: "issue", ...subtask, parent: parentRead, ...queued })
            assert.equal(withParent.route, "readRequired")
            assert.equal((withParent as { as?: string }).as, "parentPlan")
            // A parent with no published plan is an ordinary issue: the sub-issue is standalone, not an Epic Task of
            // the Project it inherited.
            const noPlan = {
                tool: "mcp__linear__get_issue",
                arguments: { id: "eng-1-uuid", fields: ["id", "uuid"] },
                response: { content: [{ type: "text", text: JSON.stringify({ id: "ENG-1", uuid: "eng-1-uuid" }) }] },
            }
            assert.deepEqual((withParent as { call: { arguments: unknown } }).call.arguments, noPlan.arguments)
            const listing = {
                tool: "mcp__linear__list_documents",
                arguments: {
                    limit: 50,
                    includeArchived: true,
                    orderBy: "createdAt",
                    fields: ["id", "title", "url", "issue", "project"],
                },
                response: { content: [{ type: "text", text: JSON.stringify({ documents: [], hasNextPage: false }) }] },
            }
            assert.deepEqual(
                strip(
                    await route(cwd, {
                        kind: "issue",
                        ...subtask,
                        parent: parentRead,
                        parentPlan: [noPlan, listing],
                        ...queued,
                    }),
                ),
                { route: "standalone", next: undefined },
            )
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })
})

describe("Umbrella branches", () => {
    // A saved plan round as the review tool leaves it: finished, with the text it reviewed.
    const reviewed = (directory: string, round: number, candidate: string) => {
        const roundDir = path.join(directory, "reviews", `plan-${round.toString().padStart(3, "0")}`)
        fs.mkdirSync(roundDir, { recursive: true })
        fs.writeFileSync(path.join(roundDir, "pass.json"), JSON.stringify({ kind: "review" }))
        fs.writeFileSync(path.join(roundDir, "outcome.json"), JSON.stringify({ exitCode: 0, signoff: "approved" }))
        fs.writeFileSync(path.join(roundDir, "candidate.md"), candidate)
    }
    const umbrellaPlan = (...tasks: string[]) => epicPlan("umbrella", undefined, ...tasks)

    it("creates an Epic's umbrella branch on accepting an umbrella plan, and keeps it after the relation changes", async () => {
        const cwd = temporaryRepository()
        try {
            const created = await init(cwd, epic("Rollout", issue(20)))
            const epicDir = path.join(cwd, created.directory)
            const epicPath = path.join(epicDir, "epic.md")
            const plan = umbrellaPlan(planTask("Parse"))
            fs.writeFileSync(epicPath, plan)
            reviewed(epicDir, 1, plan)

            // A name already taken refuses, creating nothing.
            git(cwd, ["branch", "20-rollout"])
            await assert.rejects(accept(cwd, epicDir), /a branch named 20-rollout already exists/)
            assert.equal(fs.readFileSync(epicPath, "utf-8"), plan)
            git(cwd, ["branch", "-D", "20-rollout"])

            const accepted = await accept(cwd, epicDir)
            assert.ok(accepted.state === "accepted" && accepted.umbrella.state === "created")
            // The acceptance approves the push: next names it without asking again.
            assert.match(accepted.umbrella.next, /push_umbrella_branch/)
            assert.doesNotMatch(accepted.umbrella.next, /ask the user/i)
            assert.equal(git(cwd, ["rev-parse", "20-rollout"]), git(cwd, ["rev-parse", "main"]))
            assert.equal(git(cwd, ["branch", "--show-current"]), "main", "acceptance checks out nothing")
            const status = await readEntityStatus(epicDir)
            assert.ok(status.entity === "epic")
            assert.deepEqual(status.umbrella, { name: "20-rollout" })
            assert.equal(status.accepted?.relation, "umbrella")
            // The plan carries the branch name for every clone.
            assert.deepEqual(parsePlanBranching(fs.readFileSync(epicPath, "utf-8"), "epic"), {
                relation: "umbrella",
                umbrella: "20-rollout",
            })
            // Accepting again reuses it.
            const again = await accept(cwd, epicDir)
            assert.equal(again.state === "accepted" && again.umbrella.state, "existing")

            // A relation change needs another review, and the branch stays recorded under `none`.
            const none = fs.readFileSync(epicPath, "utf-8").replace("`umbrella`", "`none`")
            fs.writeFileSync(epicPath, none)
            await assert.rejects(accept(cwd, epicDir), /Branch relation: umbrella → none/)
            await assert.rejects(
                async () => assertAcceptedTaskList(await readEntityStatus(epicDir), none),
                /Branch relation: umbrella → none/,
            )
            reviewed(epicDir, 2, none)
            const back = await accept(cwd, epicDir)
            assert.deepEqual(back.state === "accepted" && back.umbrella, { state: "none", kept: "20-rollout" })
            const after = await readEntityStatus(epicDir)
            assert.ok(after.entity === "epic")
            assert.deepEqual(after.umbrella, { name: "20-rollout" })
            assert.equal(after.accepted?.relation, "none")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("gives a Task that becomes an umbrella parent its branch, and nests a container's subtasks on the Epic's", async () => {
        const cwd = temporaryRepository()
        try {
            // An umbrella parent Task: its unused Task branch goes, and an umbrella branch of the same name replaces it.
            const started = await init(cwd, standalone("Split", issue(30)))
            const taskDir = path.join(cwd, started.directory)
            const subtasks = `# Plan\n\n## Overview\n\nSplit.\n\n## Subtasks\n\n**Branch relation:** \`umbrella\`\n\n${planTask("Parse")}`
            fs.writeFileSync(path.join(taskDir, "plan.md"), subtasks)
            reviewed(taskDir, 1, subtasks)
            const became = await accept(cwd, taskDir)
            assert.equal(became.state, "becameParent")
            assert.equal(became.umbrella.state, "created")
            const parent = await readEntityStatus(taskDir)
            assert.ok(parent.entity === "parentTask")
            assert.deepEqual(parent.umbrella, { name: "30-split" })
            assert.equal(parent.base, "main")
            assert.equal(git(cwd, ["rev-parse", "30-split"]), git(cwd, ["rev-parse", "main"]))

            // A container parent Task inside an umbrella Epic: its subtasks start from the Epic's umbrella branch.
            const created = await init(cwd, epic("Rollout", issue(40)))
            const epicDir = path.join(cwd, created.directory)
            const epicSource = umbrellaPlan(planTask("Container", "#41"))
            fs.writeFileSync(path.join(epicDir, "epic.md"), epicSource)
            reviewed(epicDir, 1, epicSource)
            await accept(cwd, epicDir)
            const container = await init(cwd, task("Container", created.directory, issue(41)))
            assert.equal(container.status.branch.start, "40-rollout")
            const containerDir = path.join(cwd, container.directory)
            const nested = `# Plan\n\n## Overview\n\nNest.\n\n## Subtasks\n\n${planTask("Leaf", "#42")}`
            fs.writeFileSync(path.join(containerDir, "plan.md"), nested)
            reviewed(containerDir, 1, nested)
            const containerAccepted = await accept(cwd, containerDir)
            assert.equal(containerAccepted.umbrella.state, "none")
            const leaf = await initializeEntity(
                {
                    entity: "task",
                    title: "Leaf",
                    slug: "leaf",
                    request: "Leaf.",
                    kind: "feature",
                    reads: githubReads({ number: 42, parent: 41 }),
                },
                { cwd, tools: catalog },
            )
            assert.equal(leaf.status.branch.start, "40-rollout")
            assert.equal(leaf.status.branch.target, "40-rollout")
        } finally {
            fs.rmSync(cwd, { recursive: true, force: true })
        }
    })

    it("syncs the umbrella branch with origin without moving a dirty checkout, and pushes it without an upstream", async () => {
        const cwd = temporaryRepository()
        const origin = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-umbrella-origin-"))
        const other = fs.mkdtempSync(path.join(os.tmpdir(), "workflow-umbrella-other-"))
        try {
            git(origin, ["init", "--bare", "-q", "-b", "main"])
            git(cwd, ["remote", "add", "origin", origin])
            git(cwd, ["push", "-q", "origin", "main"])
            const branch = "20-rollout"
            git(cwd, ["branch", "--no-track", branch, "main"])
            // Nothing writes the branch's settings in .git/config, which a sandbox keeps closed.
            const settings = () =>
                cp.spawnSync("git", ["config", "--local", "--get-regexp", `^branch\\.${branch}\\.`], {
                    cwd,
                    encoding: "utf-8",
                }).stdout

            assert.equal(syncUmbrellaBranch(cwd, branch).state, "unpushed")
            const pushed = pushUmbrellaBranch(cwd, branch)
            assert.deepEqual(pushed, {
                branch,
                remote: { name: "origin", url: origin },
                commit: git(cwd, ["rev-parse", "main"]),
            })
            assert.equal(git(origin, ["rev-parse", branch]), pushed.commit)
            assert.equal(settings(), "")
            assert.equal(syncUmbrellaBranch(cwd, branch).state, "current")

            // A child merged into it on origin: the local copy fast-forwards while it isn't checked out.
            git(other, ["clone", "-q", origin, "."])
            git(other, ["config", "user.email", "test@example.com"])
            git(other, ["config", "user.name", "Test"])
            const advance = () => {
                git(other, ["switch", "-q", branch])
                git(other, ["pull", "-q", "--ff-only"])
                git(other, ["commit", "-q", "--allow-empty", "-m", "child merged"])
                git(other, ["push", "-q", "origin", branch])
                return git(other, ["rev-parse", "HEAD"])
            }
            const first = advance()
            const moved = syncUmbrellaBranch(cwd, branch)
            assert.equal(moved.state, "fastForwarded")
            assert.equal(moved.state === "fastForwarded" && moved.commits, 1)
            assert.equal(git(cwd, ["rev-parse", branch]), first)

            // Checked out here with uncommitted changes: nothing moves, so no merged work shows as reverted.
            const second = advance()
            git(cwd, ["switch", "-q", branch])
            fs.writeFileSync(path.join(cwd, "README.md"), "editing\n")
            const dirty = syncUmbrellaBranch(cwd, branch)
            assert.equal(dirty.state, "checkedOut")
            assert.equal(git(cwd, ["rev-parse", branch]), first)
            assert.equal(fs.readFileSync(path.join(cwd, "README.md"), "utf-8"), "editing\n")
            // Clean, it fast-forwards the checkout itself.
            git(cwd, ["checkout", "--", "README.md"])
            assert.equal(syncUmbrellaBranch(cwd, branch).state, "fastForwarded")
            assert.equal(git(cwd, ["rev-parse", "HEAD"]), second)
            git(cwd, ["switch", "-q", "main"])

            // The parent's own unpushed commit is reported, not moved; a diverged branch stops.
            git(cwd, ["switch", "-q", branch])
            git(cwd, ["commit", "-q", "--allow-empty", "-m", "parent fix"])
            git(cwd, ["switch", "-q", "main"])
            assert.equal(syncUmbrellaBranch(cwd, branch).state, "ahead")
            advance()
            assert.equal(syncUmbrellaBranch(cwd, branch).state, "diverged")

            // Another clone without the branch creates it from origin, without tracking.
            git(cwd, ["branch", "-D", branch])
            const createdHere = syncUmbrellaBranch(cwd, branch)
            assert.deepEqual(createdHere, { state: "created", branch, commit: git(other, ["rev-parse", "HEAD"]) })
            assert.equal(git(cwd, ["rev-parse", branch]), git(other, ["rev-parse", "HEAD"]))
            assert.equal(settings(), "")

            git(origin, ["branch", "-D", branch])
            git(cwd, ["branch", "-D", branch])
            assert.equal(syncUmbrellaBranch(cwd, branch).state, "missing")
        } finally {
            for (const directory of [cwd, origin, other]) fs.rmSync(directory, { recursive: true, force: true })
        }
    })
})
